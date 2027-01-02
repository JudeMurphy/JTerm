#import "Session.h"
#include <fcntl.h>
#include <libproc.h>
#include <stdatomic.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <util.h>
#include <unistd.h>

// Keep nonblocking PTY drains on two serial queues. The count only selects
// whether a refill wait must leave the queue free for a different terminal.
typedef struct {
    dispatch_queue_t queue;
    atomic_uint sessions;
    // Only accessed on this serial queue.
    int previous;
    unsigned long long sharedUntil;
} ReaderQueue;

static ReaderQueue *attachReader(void) {
    static ReaderQueue queues[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INTERACTIVE,0);
        for (int i = 0; i < 2; i++)
            queues[i].queue = dispatch_queue_create("local.jterm.reader",attr);
    });
    unsigned first = atomic_load_explicit(&queues[0].sessions,memory_order_relaxed);
    unsigned second = atomic_load_explicit(&queues[1].sessions,memory_order_relaxed);
    ReaderQueue *reader = &queues[first > second];
    atomic_fetch_add_explicit(&reader->sessions,1,memory_order_relaxed);
    return reader;
}

static atomic_uint refillWorkers;
static atomic_ullong directUntil;

// A third concurrent refill can starve writers. Drain directly for one interval.
static bool reserveRefill(unsigned long long now) {
    if (now < atomic_load_explicit(&directUntil,memory_order_relaxed)) return false;
    if (atomic_fetch_add_explicit(&refillWorkers,1,memory_order_relaxed) < 2) return true;
    atomic_fetch_sub_explicit(&refillWorkers,1,memory_order_relaxed);
    atomic_store_explicit(&directUntil,now+1000000,memory_order_relaxed);
    return false;
}

typedef enum { DrainAvailable, DrainBrief, DrainBatch } Drain;
typedef struct {
    unsigned long long quietUntil, timedOut;
    BOOL continuation;
} ReadState;

// A queue is needed only for a blocking refill, never for idle tabs or key echoes.
static int refillQueue(int fd) {
    int queue = kqueue();
    if (queue < 0) return -1;
    struct kevent readable;
    EV_SET(&readable,fd,EVFILT_READ,EV_ADD|EV_CLEAR,0,0,NULL);
    if (kevent(queue,&readable,1,NULL,0,NULL) >= 0) return queue;
    close(queue);
    return -1;
}

enum { BatchSize = 65536 };
static size_t readPTY(int fd, char *bytes, Drain mode, ReadState *state, BOOL *eof) {
    size_t capacity = mode == DrainBrief ? 8192 : BatchSize;
    size_t used = 0;
    int retries = 0, arrivals = -1;
    unsigned long long until = 0;
    while (used < capacity) {
        ssize_t n = read(fd,bytes+used,capacity-used);
        if (n > 0) {
            used += n;
            // A short first read in brief mode is usually a prompt or a key echo.
            if (mode == DrainAvailable || (mode == DrainBrief && used < 1024)) break;
            retries = 0;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n == 0 || errno != EAGAIN) { *eof = YES; break; }
        // macOS delivers bulk output in 1 KiB pieces. Never wait on a short reply.
        if (!used || used%1024) break;
        if (!retries && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) <
                atomic_load_explicit(&directUntil,memory_order_relaxed)) break;
        // Remember empty waits at each 1 KiB boundary below 64 KiB.
        _Static_assert(BatchSize <= 64*1024, "one timeout bit per KiB");
        unsigned long long bit = 1ULL << (used / 1024);
        if (retries == 24 && (mode == DrainBrief ||
                (!state->continuation && (state->timedOut & bit) &&
                 clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < state->quietUntil))) break;
        if (++retries <= 48) {
            for (int i=0; i<32; i++) {
#if defined(__arm64__)
                __builtin_arm_yield();
#elif defined(__x86_64__)
                __builtin_ia32_pause();
#endif
            }
            continue;
        }

        unsigned long long now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now < state->quietUntil && (state->timedOut & bit)) break;
        // Allow up to 1 ms per slow refill and 4 ms per batch.
        if (!until) until = now+4000000;
        if (now >= until) break;
        if (arrivals < 0 && (arrivals = refillQueue(fd)) < 0) break;
        struct kevent event;
        struct timespec limit = {.tv_nsec=MIN(1000000,until-now)};
        int ready = kevent(arrivals,NULL,0,&event,1,&limit);
        if (!ready && limit.tv_nsec == 1000000) {
            if (now >= state->quietUntil) {
                state->quietUntil = now+1000000000;
                state->timedOut = 0;
            }
            state->timedOut |= bit;
        }
        if (ready <= 0) break;
        retries = 0;
    }
    if (arrivals >= 0) close(arrivals);
    if (used) state->continuation = used%1024 == 0;
    return used;
}

@implementation Session {
    Terminal _term;
    __weak NSView<SessionDisplay> *_view;
    int _fd;
    pid_t _pid;
    dispatch_source_t _reader, _writer;
    NSMutableData *_outgoing;
    NSUInteger _sent;
}

- (Terminal *)terminal { return &_term; }

- (NSString *)directory {
    struct proc_vnodepathinfo paths;
    if (_fd >= 0 && proc_pidinfo(_pid,PROC_PIDVNODEPATHINFO,0,&paths,sizeof paths)==sizeof paths)
        return @(paths.pvi_cdir.vip_path);
    return NSHomeDirectory();
}

- (NSString *)tty {
    char name[128];
    return _fd >= 0 && ioctl(_fd,TIOCPTYGNAME,name) == 0 ? @(name) : @"";
}

- (NSString *)process {
    char name[PROC_PIDPATHINFO_MAXSIZE];
    pid_t group = _fd >= 0 ? tcgetpgrp(_fd) : -1;
    return group > 0 && proc_name(group,name,sizeof name)>0 ? @(name) : @"zsh";
}

- (BOOL)canQueue:(NSUInteger)length {
    return _fd >= 0 && length <= 16*1024*1024-_outgoing.length;
}

- (BOOL)busy {
    pid_t group = _fd >= 0 ? tcgetpgrp(_fd) : -1;
    return group > 0 && group != _pid;
}

- (instancetype)initWithRows:(int)rows cols:(int)cols directory:(NSString *)directory view:(NSView<SessionDisplay> *)view error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _view = view;
    _fd = -1;
    terminalInit(&_term,rows,cols);
    vterm_output_set_callback(_term.vt,output,(__bridge void *)self);
    const char *home = NSHomeDirectory().fileSystemRepresentation;
    const char *path = directory.fileSystemRepresentation;
    struct winsize size = {rows, cols, 0, 0};
    int master;
    _pid = forkpty(&master,NULL,NULL,&size);
    if (_pid == 0) {
        if ((!path || chdir(path) != 0) && chdir(home) != 0) _exit(126);
#ifdef M4TERM_TEST
        execl("/bin/zsh", "zsh", "-f", (char *)NULL);
#else
        execl("/bin/zsh", "-zsh", (char *)NULL);
#endif
        _exit(127);
    }
    if (_pid < 0 || fcntl(master,F_SETFL,O_NONBLOCK) < 0 || fcntl(master,F_SETFD,FD_CLOEXEC) < 0) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        if (_pid > 0) { close(master); [self reap]; }
        return nil;
    }
    _fd = master;
    __weak Session *weak = self;
    ReaderQueue *reader = attachReader();
    dispatch_semaphore_t slots = dispatch_semaphore_create(4);
    _reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,master,0,reader->queue);
    __weak dispatch_source_t weakReader = _reader;
    // Each source runs one drain at a time, including when a worker takes over.
    __block ReadState state = {0};
    void (^deliver)(dispatch_source_t, Drain) = ^(dispatch_source_t source, Drain mode) {
        char bytes[BatchSize];
        BOOL eof = NO;
        size_t used = readPTY(master,bytes,mode,&state,&eof);
        if (!used && !eof) return;
        // EOF remains readable until close. Pause only this source while the main
        // thread handles EOF or the fifth outstanding chunk.
        dispatch_source_t stalled = (eof || dispatch_semaphore_wait(slots,DISPATCH_TIME_NOW)) ? source : nil;
        if (stalled) dispatch_suspend(stalled);
        NSData *chunk = [[NSData alloc] initWithBytes:bytes length:used];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weak consume:chunk eof:eof];
            if (stalled) dispatch_resume(stalled);
            else dispatch_semaphore_signal(slots);
        });
    };
    dispatch_source_set_event_handler(_reader, ^{
        dispatch_source_t source = weakReader;
        if (!source) return;
        BOOL alone = atomic_load_explicit(&reader->sessions,memory_order_relaxed) == 1;
        unsigned long long now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (reader->previous != master) {
            reader->previous = master;
            reader->sharedUntil = now+1000000;
        }
        if (dispatch_source_get_data(source) < 1024 || !reserveRefill(now)) {
            deliver(source,alone ? DrainBrief : DrainAvailable);
        } else if (!state.continuation && (alone || now >= reader->sharedUntil)) {
            // Keep the first burst local. Leave the queue free for tabs that open mid-stream.
            deliver(source,alone ? DrainBatch : DrainBrief);
            atomic_fetch_sub_explicit(&refillWorkers,1,memory_order_relaxed);
        } else {
            // Only this PTY pauses. Keep its descriptor open through the last read.
            dispatch_suspend(source);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0), ^{
                deliver(source,DrainBatch);
                atomic_fetch_sub_explicit(&refillWorkers,1,memory_order_relaxed);
                // Publish the worker's read state to the next handler and cancellation.
                dispatch_async(reader->queue, ^{ dispatch_resume(source); });
            });
        }
    });
    dispatch_source_set_cancel_handler(_reader, ^{
        atomic_fetch_sub_explicit(&reader->sessions,1,memory_order_relaxed);
        close(master);
    });
    dispatch_activate(_reader);
    return self;
}

- (void)resizeRows:(int)rows cols:(int)cols {
    if (rows == _term.rows && cols == _term.cols) return;
    struct winsize size = {rows, cols, 0, 0};
    terminalResize(&_term,rows,cols);
    if (_fd >= 0) ioctl(_fd,TIOCSWINSZ,&size);
}

- (void)consume:(NSData *)chunk eof:(BOOL)eof {
    if (_fd < 0) return;
    if (chunk.length) {
        terminalFeed(&_term,chunk.bytes,chunk.length);
        [_view sessionUpdated];
    }
    if (eof) { [self close]; [_view.window close]; }
}

- (void)writeReady {
    while (_sent < _outgoing.length) {
        ssize_t n = write(_fd,(const char *)_outgoing.bytes+_sent,_outgoing.length-_sent);
        if (n > 0) { _sent += n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && errno == EAGAIN) {
            if (_writer) return;
            int fd = fcntl(_fd,F_DUPFD_CLOEXEC,0);
            if (fd >= 0) {
                __weak Session *weak = self;
                _writer = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE,fd,0,dispatch_get_main_queue());
                dispatch_source_set_event_handler(_writer, ^{ [weak writeReady]; });
                dispatch_source_set_cancel_handler(_writer, ^{ close(fd); });
                dispatch_activate(_writer);
                return;
            }
        }
        NSBeep();
        break;
    }
    if (_writer) { dispatch_source_cancel(_writer); _writer = nil; }
    _outgoing = nil;
    _sent = 0;
}

static void output(const char *s, size_t n, void *ctx) {
    Session *session = (__bridge Session *)ctx;
    if (session->_fd < 0 || !n) return;
    if (!session->_outgoing) {
        ssize_t sent = write(session->_fd,s,n);
        if (sent == n) return;
        if (sent > 0) { s += sent; n -= sent; }
        session->_outgoing = [NSMutableData data];
    } else if (session->_sent >= 65536) {
        [session->_outgoing replaceBytesInRange:NSMakeRange(0,session->_sent) withBytes:NULL length:0];
        session->_sent = 0;
    }
    if (session->_outgoing.length + n > 16*1024*1024) { NSBeep(); return; }
    [session->_outgoing appendBytes:s length:n];
    // After EAGAIN the write source will drain small queued replies together.
    // Keep trying synchronously for large pastes as the queue grows.
    if (!session->_writer || session->_outgoing.length >= 65536) [session writeReady];
}

- (void)send:(NSString *)string {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    output(data.bytes,data.length,(__bridge void *)self);
}

- (void)reap {
    pid_t child = _pid;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        while (waitpid(child,NULL,0) < 0 && errno == EINTR) {}
    });
}

- (void)close {
    if (_fd < 0) return;
    _fd = -1;
    if (_writer) { dispatch_source_cancel(_writer); _writer = nil; }
    _outgoing = nil;
    dispatch_source_cancel(_reader);
    [self reap];
}

- (void)dealloc {
    [self close];
    terminalFree(&_term);
}
@end
