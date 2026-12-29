#import "Session.h"
#include <fcntl.h>
#include <libproc.h>
#include <stdatomic.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <util.h>
#include <unistd.h>

// Scheduling hints only. Neither value transfers session data between queues.
static atomic_uint activeReaders;
static atomic_ullong directUntil;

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
    // A source serializes its handlers. Keep parsing and all view access on the main thread.
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0);
    dispatch_semaphore_t slots = dispatch_semaphore_create(4);
    // Without a queue the wait fails at once and the bytes go out as they are.
    int arrivals = kqueue();
    struct kevent readable;
    EV_SET(&readable,master,EVFILT_READ,EV_ADD|EV_CLEAR,0,0,NULL);
    kevent(arrivals,&readable,1,NULL,0,NULL);
    _reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,master,0,queue);
    dispatch_source_set_event_handler(_reader, ^{
        char bytes[65536];
        size_t used = 0;
        BOOL eof = NO;
        int retries = 0;
        unsigned long long until = 0;
        unsigned readers = 0;
        while (used < sizeof bytes) {
            ssize_t n = read(master, bytes+used, sizeof bytes-used);
            if (n > 0) { used += n; retries = 0; continue; }
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 && errno == EAGAIN) {
                // macOS delivers bulk output in 1 KiB pieces. Never wait on a short reply.
                if (used && used%1024 == 0) {
                    // Five simultaneous bulk drains can starve the PTY writers. For one
                    // refill interval let dispatch wake readers instead of polling.
                    if (!retries) {
                        unsigned long long now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                        if (!readers && used >= 8192)
                            readers = atomic_fetch_add_explicit(&activeReaders,1,memory_order_relaxed)+1;
                        if (readers >= 5)
                            atomic_store_explicit(&directUntil,now+1000000,memory_order_relaxed);
                        if (now < atomic_load_explicit(&directUntil,memory_order_relaxed)) break;
                    }
                    if (++retries > 48) {
                        // A busy Mac refills slower. Sleep for the next piece instead of waking the main thread for each one,
                        // up to 1 ms for a piece and 4 ms for a batch.
                        unsigned long long now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                        if (!until) until = now+4000000;
                        if (now >= until) break;
                        struct kevent event;
                        struct timespec limit = {.tv_nsec=MIN(1000000,until-now)};
                        if (kevent(arrivals,NULL,0,&event,1,&limit) <= 0) break;
                        retries = 0;
                        continue;
                    }
                    for (int i=0; i<32; i++) {
#if defined(__arm64__)
                        __builtin_arm_yield();
#elif defined(__x86_64__)
                        __builtin_ia32_pause();
#endif
                    }
                    continue;
                }
            } else eof = YES;
            break;
        }
        if (readers) atomic_fetch_sub_explicit(&activeReaders,1,memory_order_relaxed);
        if (!used && !eof) return;
        dispatch_semaphore_wait(slots,DISPATCH_TIME_FOREVER);
        NSData *chunk = [[NSData alloc] initWithBytes:bytes length:used];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weak consume:chunk eof:eof];
            dispatch_semaphore_signal(slots);
        });
    });
    dispatch_source_set_cancel_handler(_reader, ^{
        if (arrivals >= 0) close(arrivals);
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
    [session writeReady];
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
