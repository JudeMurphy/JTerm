// The PTY reader against scripted reads. No window, no shell and no real waiting.
#import "../Session.h"
#include <assert.h>
#include <errno.h>
#include <sys/event.h>
#include <unistd.h>

static const char *_Atomic script;
static int waits, emptyReads;
static BOOL noDescriptor;

static int openQueue(void) {
    if (noDescriptor) { errno = EMFILE; return -1; }
    return kqueue();
}
static size_t fed[8];
static int feeds;
static long gap;                    // How long the next piece takes to come, in ns.
static unsigned long long start = 1, elapsed;  // The clock only moves while the reader waits.

// K is a full 1 KiB piece, s a short one, . an empty read until the next wait, 0 the end.
static char sampleStep(void) {
    const char *s = script;
    // ! models a feed advancing the script just after we observe an empty read.
    if (*s == '!') { script++; return '.'; }
    if (*s == '+') { elapsed += 1000000000; script++; s++; }
    return *s;
}
static ssize_t scriptedRead(void) {
    char step = sampleStep();
    if (step == 'K') { script++; return 1024; }
    if (step == 's') { script++; return 5; }
    if (step == '.') { emptyReads++; errno = EAGAIN; return -1; }
    return 0;
}
static int scriptedWait(int count, const struct timespec *limit) {
    if (!count) return 0;
    assert(limit && !limit->tv_sec && limit->tv_nsec <= 1000000);
    waits++;
    elapsed += gap < limit->tv_nsec ? gap : limit->tv_nsec;
    if (gap > limit->tv_nsec) return 0;
    if (*script == '.') script++;
    return *script && *script != '.';
}
static void scriptedFeed(size_t n) {
    assert(feeds < 8);
    fed[feeds++] = n;
    // A reply or a timed-out batch leaves the reader stopped at an empty read.
    if (*script == '.') script++;
}

static BOOL stopped;
static void watchCancel(dispatch_source_t source, dispatch_block_t handler) {
    dispatch_source_set_cancel_handler(source, ^{
        handler();
        dispatch_async(dispatch_get_main_queue(), ^{ stopped = YES; });
    });
}

// The scripted sessions run one at a time. A worker must hand the read state back
// to its source queue before another handler or the cancel callback can use it.
static dispatch_queue_t owner;
static dispatch_source_t watchSource(dispatch_source_type_t type, uintptr_t handle,
                                     unsigned long mask, dispatch_queue_t queue) {
    if (type == DISPATCH_SOURCE_TYPE_READ) owner = queue;
    return dispatch_source_create(type,handle,mask,queue);
}
static void checkResume(dispatch_source_t source) {
    if (![NSThread isMainThread]) dispatch_assert_queue(owner);
    dispatch_resume(source);
}

#define dispatch_source_create watchSource
#define dispatch_resume checkResume
#define dispatch_source_set_cancel_handler watchCancel
#define kqueue() openQueue()
#define read(fd,bytes,size) scriptedRead()
#define dispatch_source_get_data(source) 1024
#define kevent(queue,changes,n,events,count,limit) scriptedWait(count,limit)
#define clock_gettime_nsec_np(clock) elapsed
#define terminalFeed(term,bytes,size) scriptedFeed(size)
#define execl(...) execl("/usr/bin/true","true",(char *)NULL)
#include "../Session.m"

@interface Sink : NSView <SessionDisplay>
@end
@implementation Sink
- (void)sessionUpdated {}
@end

static void run(const char *steps, int count, size_t first, int expectedWaits) {
    @autoreleasepool {
        stopped = NO;
        script = steps;
        waits = feeds = emptyReads = 0;
        elapsed = start;
        NSError *error = nil;
        Session *session = [[Session alloc] initWithRows:4 cols:20 directory:@"/" view:[Sink new] error:&error];
        assert(session && !error);
        // Closing the tab can precede cancellation and release of its last refill slot.
        while (!stopped) CFRunLoopRunInMode(kCFRunLoopDefaultMode,5,true);
        assert(!session.tty.length);
        printf("%-10s %d deliveries, first %zu, %d waits\n",steps,feeds,fed[0],waits);
        assert(feeds == count && fed[0] == first && waits == expectedWaits);
    }
}

static void repeatedBoundary(void) {
    char bytes[BatchSize];
    BOOL eof = NO;
    ReadState state = {.quietUntil = 1, .timedOut = 1ULL << 1};
    // One short retry budget for a known boundary. Keep the full one if more follows.
    for (int i=0; i<2; i++) {
        script = "K.";
        emptyReads = 0;
        assert(readPTY(-1,bytes,DrainBatch,&state,&eof) == 1024 && !eof);
        assert(emptyReads == (i ? 49 : 25) && !waits);
    }
}

// A prompt or key echo can return immediately. The next event delivers any remaining bytes and EOF.
static void briefReply(void) {
    char bytes[BatchSize];
    ReadState state = {.continuation = YES};
    BOOL eof = NO;
    script = "s.";
    assert(readPTY(-1,bytes,DrainBrief,&state,&eof) == 5 && !eof);
    assert(!state.continuation && !emptyReads);
    script = "s0";
    assert(readPTY(-1,bytes,DrainBrief,&state,&eof) == 5 && !eof);
    assert(readPTY(-1,bytes,DrainBrief,&state,&eof) == 0 && eof);
}

static void availableThenEOF(void) {
    char bytes[BatchSize];
    ReadState state = {0};
    BOOL eof = NO;
    // Yield after one read even if another chunk and the final short reply are ready.
    script = "KKs";
    for (int i=0; i<3; i++) {
        size_t n = readPTY(-1,bytes,DrainAvailable,&state,&eof);
        assert(n == (i == 2 ? 5 : 1024) && !eof);
    }
    assert(readPTY(-1,bytes,DrainAvailable,&state,&eof) == 0 && eof);
}

int main(void) {
    alarm(10);
    briefReply();
    availableThenEOF();
    repeatedBoundary();
    script = "!K";
    assert(scriptedRead() == -1 && errno == EAGAIN);
    assert(scriptedRead() == 1024 && scriptedRead() == 0);
    run("K.K.K.K",1,4096,3);   // Slow bulk output reaches the main thread as one batch.
    run("KKs.",1,2053,0);      // A short piece never waits.
    run("K..K",2,1024,1);      // An exact 1 KiB reply goes out after one bounded wait.
    run("KKKKKKKK.K",1,9216,1);
    assert(emptyReads > 1);
    run("KKKKKKK.K",1,8192,1);
    // A third reader must stop polling even if it has a queue to itself.
    assert(reserveRefill(elapsed) && reserveRefill(elapsed));
    run("KKKKKKKK.K",2,8192,0);
    assert(refillWorkers == 2);
    refillWorkers -= 2;
    assert(!reserveRefill(elapsed));
    run("K.K",2,1024,0);        // Peers also stop polling during this burst.
    start += 1000000;           // At expiry a single reader coalesces again.
    run("K.K",1,2048,1);
    assert(refillWorkers == 0);
    gap = 500000;
    run("K.K.K.K",1,4096,3);   // A busy Mac that needs 0.5 ms per piece still gets one batch.
    run("K.K.K.K.K.K.K.K.K.K.K.K",2,9216,10); // Steady small output is not held back over 4 ms.
    gap = 3000000;
    run("K.K",2,1024,1);       // One missing piece costs 1 ms, not 3.
    run("K.K.K.K",4,1024,1);   // Repeated 1 KiB replies pay for only one empty wait.
    run("K.K.KK.K.+K.K",6,1024,3); // 1 and 2 KiB expire together after a second.
    noDescriptor = YES;
    run("K.K",2,1024,0);       // Neither descriptor nor batch allocation failure can lose output.
}
