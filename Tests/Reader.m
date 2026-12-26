// The PTY reader against scripted reads. No window, no shell and no real waiting.
#import "../Session.h"
#include <assert.h>
#include <errno.h>
#include <sys/event.h>
#include <unistd.h>

static const char *_Atomic script;
static int waits;
static size_t fed[8];
static int feeds;

// K is a full 1 KiB piece, s a short one, . an empty read until the next wait, 0 the end.
static ssize_t scriptedRead(void) {
    if (*script == 'K') { script++; return 1024; }
    if (*script == 's') { script++; return 5; }
    if (*script == '.') { errno = EAGAIN; return -1; }
    return 0;
}
static int scriptedWait(int count, const struct timespec *limit) {
    if (!count) return 0;
    assert(limit && !limit->tv_sec && limit->tv_nsec <= 1000000);
    waits++;
    if (*script == '.') script++;
    return *script && *script != '.';
}
static void scriptedFeed(size_t n) {
    assert(feeds < 8);
    fed[feeds++] = n;
    // A reply or a timed-out batch leaves the reader stopped at an empty read.
    if (*script == '.') script++;
}

#define read(fd,bytes,size) scriptedRead()
#define kevent(queue,changes,n,events,count,limit) scriptedWait(count,limit)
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
        script = steps;
        waits = feeds = 0;
        NSError *error = nil;
        Session *session = [[Session alloc] initWithRows:4 cols:20 directory:@"/" view:[Sink new] error:&error];
        assert(session && !error);
        while (session.tty.length) CFRunLoopRunInMode(kCFRunLoopDefaultMode,5,true);
        printf("%-10s %d deliveries, first %zu, %d waits\n",steps,feeds,fed[0],waits);
        assert(feeds == count && fed[0] == first && waits == expectedWaits);
    }
}

int main(void) {
    run("K.K.K.K",1,4096,3);   // Slow bulk output reaches the main thread as one batch.
    run("KKs.",1,2053,0);      // A short piece never waits.
    run("K..K",2,1024,1);      // An exact 1 KiB reply goes out after one bounded wait.
}
