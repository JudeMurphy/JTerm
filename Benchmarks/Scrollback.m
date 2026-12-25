// Time JTerm's actual Find and history methods without a PTY or window.
#define main terminalMain
#import "../App.m"
#undef main
#include <assert.h>
#include <time.h>

@implementation TerminalView (Benchmark)
- (void)benchmark:(const char *)mode {
    BOOL ultrawide = !strcmp(mode,"--ultrawide");
    BOOL wide = ultrawide || !strcmp(mode,"--wide");
    BOOL rgb = !strcmp(mode,"--rgb");
    BOOL styled = !strcmp(mode,"--styled");
    BOOL selection = wide || rgb || styled || !strcmp(mode,"--selection");
    BOOL find = !strcmp(mode,"--search");
    BOOL colored = selection || find || !strcmp(mode,"--color");
    static Terminal term;
    _t = &term;
    terminalInit(_t,29,ultrawide ? 640 : wide ? 320 : 104);
    const char *prefix[] = {"log message", "\033[1;32mPASS\033[0m test", "café 日本語 Δοκιμή → "};
    if (rgb || styled) prefix[1] = "\033[38;2;128;80;28mPASS\033[0m\033[48;5;18m test\033[0m";
    int stride = styled ? 128 : 64;
    char block[128*256];
    uint64_t feed = 0;
    for (int i=0; i<20; i++) {
        for (int j=0; j<256; j++) {
            char *p = block+stride*j;
            int n = snprintf(p,stride-2,"%05d %s ",i*256+j,prefix[colored ? 1 : j%3]);
            assert(n>0 && n<stride-2);
            memset(p+n,'A'+j%26,stride-2-n);
            memcpy(p+stride-2,"\r\n",2);
        }
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        terminalFeed(_t,block,stride*256);
        feed += clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
    }
    if (find) {
        terminalFeed(_t,"test FAILED",11);
        _query = @"test failed";
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        [self findPrevious:NO];
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
        assert([[self textInRange:_selection] isEqual:@"test FAILED"]);
        printf("%.4f\n",elapsed*1e-6);
        terminalFree(_t);
        return;
    }
    terminalFeed(_t,"NeeDle",6);
    assert(_t->history==HistoryLimit);
    if (colored) {
        if (selection) [self selectAll:nil];
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        NSString *text = selection ? [self textInRange:_selection] : self.history;
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
        // Check every cell of text after stopping the clock.
        NSMutableString *expected = [NSMutableString string];
        for (int i=20*256-HistoryLimit-28; i<20*256; i++) {
            char fill[128] = {0};
            memset(fill,'A'+(i%256)%26,stride-2-7-strlen(prefix[1]));
            [expected appendFormat:@"%05d PASS test %s\n",i,fill];
        }
        [expected appendString:@"NeeDle"];
        assert([text isEqual:expected]);
        if (wide || rgb || styled) printf("%.4f\n",feed*1e-6);
        printf("%.4f\n",elapsed*1e-6);
        if (selection) {
            for (int i=0; i<10; i++) @autoreleasepool {
                terminalFeed(_t,"!",1);
                [expected appendString:@"!"];
                start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                NSString *current = [self textInRange:_selection];
                elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
                assert([current isEqual:expected]);
                printf("%.4f\n",elapsed*1e-6);
            }
        }
        terminalFree(_t);
        return;
    }
    _query = @"needle";
    puts("run,find_ms,history_ms");
    for (int i=0; i<=10; i++) @autoreleasepool {
        [self followPrompt];
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        [self findPrevious:NO];
        uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        assert([[self textInRange:_selection] isEqual:@"NeeDle"]);
        uint64_t begin = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        NSString *text = self.history;
        uint64_t stop = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        assert(text.length==224224 && [text hasSuffix:@"NeeDle"]);
        printf("%d,%.4f,%.4f\n",i,(end-start)*1e-6,(stop-begin)*1e-6);
    }
    terminalFree(_t);
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [[[TerminalView alloc] initWithFrame:NSZeroRect] benchmark:argc==2 ? argv[1] : ""];
    }
}
