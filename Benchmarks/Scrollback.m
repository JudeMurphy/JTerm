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
    BOOL emoji = !strcmp(mode,"--emoji");
    BOOL decomposed = !strcmp(mode,"--decomposed");
    BOOL live = !strcmp(mode,"--live");
    BOOL viewport = live || !strcmp(mode,"--viewport");
    BOOL section = !strcmp(mode,"--section");
    BOOL progress = !strcmp(mode,"--progress");
    BOOL paths = !strcmp(mode,"--paths");
    BOOL files = paths || !strcmp(mode,"--files");
    BOOL build = progress || !strcmp(mode,"--build");
    BOOL marker = !strcmp(mode,"--marker");
    BOOL changes = !strcmp(mode,"--changes");
    BOOL status = !strcmp(mode,"--status");
    BOOL symbols = changes || status || !strcmp(mode,"--symbols");
    BOOL navigate = !strcmp(mode,"--navigate");
    BOOL selection = wide || rgb || styled || emoji || decomposed || !strcmp(mode,"--selection");
    BOOL find = files || build || marker || symbols || !strcmp(mode,"--search");
    BOOL colored = selection || find || !strcmp(mode,"--color");
    static Terminal term;
    _t = &term;
    terminalInit(_t,29,ultrawide ? 640 : wide ? 320 : 104);
    const char *prefix[] = {"log message", "\033[1;32mPASS\033[0m test", "café 日本語 Δοκιμή → "};
    if (rgb || styled) prefix[1] = "\033[38;2;128;80;28mPASS\033[0m\033[48;5;18m test\033[0m";
    if (emoji) prefix[1] = "🟢 \033[32mPASS\033[0m 🧪 ";
    if (decomposed) prefix[1] = "\033[32mPASS\033[0m cafe\u0301/re\u0301sume\u0301.txt";
    if (symbols) prefix[1] = "✅ \033[32mPASS\033[0m 日本語/test";
    int stride = styled ? 128 : 64;
    char block[128*256];
    uint64_t feed = 0;
    for (int i=0; i<20; i++) {
        size_t used = 0;
        for (int j=0; j<256; j++) {
            if (files) {
                int n = snprintf(block+used,sizeof block-used,
                    "%scrates/pkg_%03d/src/lib_test.rs%s:%s%d%s:pub fn build_case_%03d() {}\r\n",
                    paths ? "\033[35m" : "",i,paths ? "\033[0m" : "",
                    paths ? "\033[32m" : "",2*j+1,paths ? "\033[0m" : "",j);
                assert(n>0 && n<sizeof block-used);
                used += n;
                continue;
            }
            if (build) {
                int n = snprintf(block+used,sizeof block-used,"   Compiling %s_%05d v0.%d.%d\r\n",progress ? "profiles" : "core_utils",i*256+j,i,j);
                assert(n>0 && n<sizeof block-used);
                used += n;
                continue;
            }
            char *p = block+stride*j;
            const char *label = navigate && i%2==0 && j==29 ? "\033[31mFAILED\033[0m" : prefix[colored ? 1 : j%3];
            int n = snprintf(p,stride-2,"%05d %s ",i*256+j,label);
            assert(n>0 && n<stride-2);
            memset(p+n,'A'+j%26,stride-2-n);
            memcpy(p+stride-2,"\r\n",2);
        }
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        terminalFeed(_t,block,build || files ? used : stride*256);
        feed += clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
    }
    if (changes) {
        NSArray<NSString *> *queries = @[@"❌", @"⚠", @"🛑", @"🚨"];
        NSString *last = [queries componentsJoinedByString:@" "];
        terminalFeed(_t,last.UTF8String,strlen(last.UTF8String));
        uint64_t elapsed = 0;
        for (NSString *needle in queries) {
            [self followPrompt];
            _query = needle;
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            [self findPrevious:NO];
            elapsed += clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
            assert([[self textInRange:_selection] isEqual:needle]);
        }
        printf("%.4f\n",elapsed*1e-6);
        terminalFree(_t);
        return;
    }
    if (find) {
        NSString *last = files ? @"src/lib.rs" : build || status ? @"ERROR" : marker || symbols ? @"❌" : @"test FAILED";
        NSString *line = files ? @"crates/main/src/lib.rs:18:pub fn build() {}" : last;
        terminalFeed(_t,line.UTF8String,strlen(line.UTF8String));
        _query = files ? @"src/LIB.rs" : build || status ? @"error" : marker || symbols ? last : @"test failed";
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        [self findPrevious:NO];
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
        assert([[self textInRange:_selection] isEqual:last]);
        printf("%.4f\n",elapsed*1e-6);
        terminalFree(_t);
        return;
    }
    terminalFeed(_t,"NeeDle",6);
    assert(_t->history==HistoryLimit);
    if (viewport || section) {
        // Select across the last 1,024 saved lines, cutting both end rows.
        NSRange range = section ? NSMakeRange((HistoryLimit-1024)*104+6,1023*104+10)
                                : NSMakeRange(HistoryLimit*104,29*104);
        NSString *expected = nil;
        for (int i=0; i<=10; i++) @autoreleasepool {
            if (live && i) terminalFeed(_t,"!",1);
            int reads = i && !live ? 32 : 1;
            NSString *text = nil;
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            for (int j=0; j<reads; j++)
                text = section ? [self textInRange:range] : [self accessibilityValue];
            uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
            if (!i || live) expected = [self textInRange:range cacheRows:NO];
            assert(text.length && [text isEqual:expected]);
            if (viewport) assert([text hasSuffix:live && i ? @"!" : @"NeeDle"]);
            printf("%.6f\n",elapsed*1e-6/reads);
        }
        terminalFree(_t);
        return;
    }
    if (navigate) {
        _query = @"failed";
        // Walk eight retained failures, then revisit all eight in reverse.
        for (int run=0; run<=10; run++) @autoreleasepool {
            [self followPrompt];
            NSRange hits[16];
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            for (int i=0; i<16; i++) {
                [self findPrevious:i>=8];
                hits[i] = _selection;
            }
            uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
            for (int i=0; i<16; i++) {
                int index = i<8 ? i : (22-i)%8;
                NSRange expected = NSMakeRange((28+29+index*512)*104+6,6);
                assert(NSEqualRanges(expected,hits[i]));
                assert([[self textInRange:hits[i]] isEqual:@"FAILED"]);
            }
            printf("%.6f\n",elapsed*1e-6);
        }
        terminalFree(_t);
        return;
    }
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
            NSString *format = emoji ? @"%05d 🟢 PASS 🧪  %s\n" :
                decomposed ? @"%05d PASS cafe\u0301/re\u0301sume\u0301.txt %s\n" : @"%05d PASS test %s\n";
            [expected appendFormat:format,i,fill];
        }
        [expected appendString:@"NeeDle"];
        assert(text.length==expected.length && [text isEqual:expected]);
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
    NSString *expected = nil;
    for (int i=0; i<=10; i++) @autoreleasepool {
        // Batch repeated Find too, resetting the starting selection for each call.
        int reads = i ? 32 : 1;
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int j=0; j<reads; j++) {
            [self followPrompt];
            [self findPrevious:NO];
        }
        uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        assert([[self textInRange:_selection] isEqual:@"NeeDle"]);
        // Batch unchanged polls so each time spans multiple clock ticks.
        NSString *text = nil;
        uint64_t begin = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int j=0; j<reads; j++) text = self.history;
        uint64_t stop = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (!i) expected = [self textInRange:self.allRows cacheRows:NO];
        assert(text.length==224224 && [text hasSuffix:@"NeeDle"]);
        assert([text isEqual:expected]);
        printf("%d,%.6f,%.6f\n",i,(end-start)*1e-6/reads,(stop-begin)*1e-6/reads);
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
