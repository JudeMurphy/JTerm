// Exercise the real dispatch sources with controlled input and no child processes.
#import "../Session.h"
#include <assert.h>
#include <stdatomic.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <util.h>
#include <unistd.h>

static int peers[4], count;
static dispatch_semaphore_t entered, releaseWait, blockRead, keyRead;
static atomic_int waiting, blocks, queues, ends;
static dispatch_semaphore_t endRead;

static int openQueue(void) {
    atomic_fetch_add(&queues,1);
    return kqueue();
}

static pid_t connectReader(int *master) {
    int pair[2];
    assert(count < 4 && socketpair(AF_UNIX,SOCK_STREAM,0,pair) == 0);
    *master = pair[0];
    peers[count++] = pair[1];
    return getpid();
}

static int holdRefill(int events) {
    if (!events) return 0;
    // A third bulk reader has to deliver without waiting for either of these.
    assert(atomic_fetch_add(&waiting,1) < 2);
    dispatch_semaphore_signal(entered);
    dispatch_semaphore_wait(releaseWait,DISPATCH_TIME_FOREVER);
    atomic_fetch_sub(&waiting,1);
    return 0;
}

static ssize_t takeBlock(int fd, char *bytes, size_t size) {
    ssize_t n = read(fd,bytes,size);
    if (n == 0) {
        assert(atomic_fetch_add(&ends,1) == 0);
        dispatch_semaphore_signal(endRead);
    }
    if (n == 1024 && bytes[0] == '+') {
        assert(size == 65536);
        memset(bytes,0,size);
        return size;
    }
    if (n == 1 && bytes[0] == 'x') dispatch_semaphore_signal(keyRead);
    if (n == 1 && bytes[0] >= 'A' && bytes[0] <= 'F') {
        assert(size == 65536);
        memset(bytes,bytes[0],size);
        atomic_fetch_add(&blocks,1);
        dispatch_semaphore_signal(blockRead);
        return size;
    }
    return n;
}

static BOOL stall;
static int blocked;
static ssize_t testWrite(int fd, const void *p, size_t n) {
    if (!stall) return write(fd,p,n);
    blocked++;
    errno = EAGAIN;
    return -1;
}

#define write(fd,p,n) testWrite(fd,p,n)
#define kqueue() openQueue()
#define forkpty(master,...) connectReader(master)
#define kevent(q,ch,n,ev,count,limit) holdRefill(count)
#define read(fd,bytes,size) takeBlock(fd,bytes,size)
#include "../Session.m"
#undef write

@interface Probe : Session
@property(nonatomic,strong) NSMutableData *received;
@property(nonatomic,strong) NSData *retained;
@property(nonatomic) BOOL finished;
@end
@implementation Probe
- (void)reap {}  // Socket pair only.
- (void)consume:(NSData *)chunk eof:(BOOL)eof {
    assert([NSThread isMainThread]);
    if (!self.retained && chunk.length == 65536) self.retained = chunk;
    [self.received appendData:chunk];
    if (eof) { self.finished = YES; [self close]; }
}
@end

static void drain(Probe *p, size_t size) {
    while (p.received.length < size) CFRunLoopRunInMode(kCFRunLoopDefaultMode,1,true);
    assert(p.received.length == size);
}

int main(void) {
    @autoreleasepool {
        alarm(10);
        entered = dispatch_semaphore_create(0);
        releaseWait = dispatch_semaphore_create(0);
        keyRead = dispatch_semaphore_create(0);
        endRead = dispatch_semaphore_create(0);
        blockRead = dispatch_semaphore_create(0);
        Probe *sessions[4];
        char row[1024] = {0};
        for (int i=0; i<4; i++) {
            NSError *error = nil;
            sessions[i] = [[Probe alloc] initWithRows:4 cols:20 directory:nil view:nil error:&error];
            assert(sessions[i] && !error);
            sessions[i].received = [NSMutableData data];
            if (i == 0) {
                assert(queues == 0); // Idle PTYs need no extra descriptors.
                // Fill a batch and hold its continuation before opening the neighbors.
                row[0] = '+';
                assert(write(peers[0],row,sizeof row) == sizeof row);
                drain(sessions[0],65536);
                sessions[0].received.length = 0;
                row[0] = 0;
                assert(write(peers[0],row,sizeof row) == sizeof row);
                dispatch_semaphore_wait(entered,DISPATCH_TIME_FOREVER);
            }
        }
        assert(queues == 1);
        // Once a write source is armed, extra keys must not retry the stalled PTY.
        stall = YES;
        [sessions[3] send:@"first"];
        int attempts = blocked;
        assert(attempts > 0);
        [sessions[3] send:@"second"];
        assert(blocked == attempts);
        stall = NO;
        char keys[11];
        size_t received = 0;
        while (received < sizeof keys) {
            ssize_t n = recv(peers[3],keys+received,sizeof keys-received,MSG_DONTWAIT);
            if (n > 0) received += n;
            else {
                assert(n == -1 && errno == EAGAIN);
                CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.01,true);
            }
        }
        assert(memcmp(keys,"firstsecond",sizeof keys) == 0);
        for (int i=1; i<3; i++) {
            assert(write(peers[i],row,sizeof row) == sizeof row);
            if (i == 1) dispatch_semaphore_wait(entered,DISPATCH_TIME_FOREVER);
        }
        drain(sessions[2],sizeof row);
        assert(write(peers[3],"x",1) == 1);
        drain(sessions[3],1);
        assert(waiting == 2 && queues == 2);
        // Closing a tab cannot recycle its descriptor under the waiting reader.
        [sessions[1] close];
        sessions[1] = nil;
        assert(recv(peers[1],row,1,MSG_DONTWAIT) == -1 && errno == EAGAIN);
        for (int i=0; i<2; i++) dispatch_semaphore_signal(releaseWait);
        assert(recv(peers[1],row,1,0) == 0);
        drain(sessions[0],sizeof row);

        // Stop consuming on the main thread. Four chunks plus one in flight
        // must bound one source without preventing reads from its neighbor.
        for (char c='A'; c<='E'; c++) {
            assert(write(peers[0],&c,1) == 1);
            dispatch_semaphore_wait(blockRead,DISPATCH_TIME_FOREVER);
        }
        assert(write(peers[0],"F",1) == 1);
        dispatch_semaphore_wait(keyRead,DISPATCH_TIME_FOREVER);
        assert(write(peers[2],"x",1) == 1);
        dispatch_semaphore_wait(keyRead,DISPATCH_TIME_FOREVER);
        assert(blocks == 5);
        drain(sessions[2],sizeof row + 1);
        drain(sessions[0],sizeof row + 6*65536);
        // A consumer can keep the first full chunk while later batches cross the queue.
        assert(sessions[0].retained.length == 65536);
        const char *first = sessions[0].retained.bytes;
        for (int i=0; i<65536; i++) assert(first[i] == 0);
        const char *data = sessions[0].received.bytes;
        for (int i=0; i<6*65536; i++) assert(data[sizeof row+i] == 'A'+i/65536);
        assert(write(peers[2],"!",1) == 1 && shutdown(peers[2],SHUT_WR) == 0);
        // Keep the main queue busy after EOF. Only the neighbor should still read.
        dispatch_semaphore_wait(endRead,DISPATCH_TIME_FOREVER);
        for (int i=0; i<3; i++) {
            assert(write(peers[0],"x",1) == 1);
            dispatch_semaphore_wait(keyRead,DISPATCH_TIME_FOREVER);
        }
        while (!sessions[2].finished) CFRunLoopRunInMode(kCFRunLoopDefaultMode,1,true);
        assert(sessions[2].received.length == sizeof row + 2);
        assert(((const char *)sessions[2].received.bytes)[sizeof row+1] == '!');
        for (int i=0; i<4; i++) {
            [sessions[i] close];
            close(peers[i]);
        }
        puts("Two simultaneous waits, key echo, bounded reads and ordered resumption passed");
    }
}
