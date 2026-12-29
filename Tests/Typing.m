// Types into a window that is never shown and never takes the keyboard.
// Started with an argument, this program is the one typed into: it answers each read in hex,
// and a question mark with the number of bytes so far.
#define main terminalMain
#import "../App.m"
#undef main
#include <assert.h>
#import <objc/runtime.h>
#import <Metal/Metal.h>
#include <termios.h>

static id<CAMetalDrawable> last;
@interface CAMetalLayer (Typing) @end
@implementation CAMetalLayer (Typing)
- (id<CAMetalDrawable>)typingDrawable { return last = [self typingDrawable]; }
@end

static int answer(void) {
    struct termios mode;
    tcgetattr(0,&mode);
    cfmakeraw(&mode);
    tcsetattr(0,TCSANOW,&mode);
    dprintf(1,"\033[2J\033[H<");
    unsigned char bytes[64];
    int total = 0;
    for (ssize_t n; (n = read(0,bytes,sizeof bytes)) > 0; ) {
        dprintf(1,"\033[2J\033[H");
        total += n;
        if (n == 1 && *bytes == '?') dprintf(1,"%d bytes",total);
        else for (ssize_t i=0; i<n; i++) dprintf(1,"%02x",bytes[i]);
        dprintf(1,"<");
    }
    return 0;
}

static NSString *line(TerminalView *view) {
    NSMutableString *text = [NSMutableString string];
    Terminal *t = view.session.terminal;
    for (int col=0; col<t->cols; col++) {
        uint32_t c = terminalCell(t,0,col).chars[0];
        if (c && c < 128) [text appendFormat:@"%c",c];
    }
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

// Runs until the first line is as expected. The limit only ends a broken run.
static void expect(TerminalView *view, NSString *text, const char *name) {
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:10];
    while (![line(view) isEqual:text]) {
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        if (limit.timeIntervalSinceNow < 0) {
            printf("%s: expected %s, got %s\n",name,text.UTF8String,line(view).UTF8String);
            exit(1);
        }
    }
}

static void press(TerminalView *view, NSString *text, NSString *plain, unsigned short code, NSEventModifierFlags flags) {
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags timestamp:0
        windowNumber:view.window.windowNumber context:nil characters:text charactersIgnoringModifiers:plain isARepeat:NO keyCode:code];
    [view.window sendEvent:event];
}

// Pixels of the first cell that are not background.
static int ink(TerminalView *view) {
    [view updateLayer];
    id<MTLTexture> screen = last.texture;
    id<MTLBuffer> copy = [screen.device newBufferWithLength:screen.width*screen.height*4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cmd = [[[view valueForKey:@"_renderer"] valueForKey:@"_queue"] commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    [blit copyFromTexture:screen sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
        sourceSize:MTLSizeMake(screen.width,screen.height,1) toBuffer:copy destinationOffset:0
        destinationBytesPerRow:screen.width*4 destinationBytesPerImage:screen.width*screen.height*4];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    Terminal *t = view.session.terminal;
    NSSize cell = [[view valueForKey:@"_renderer"] cellSize];
    CGFloat scale = view.window.backingScaleFactor;
    int w = cell.width*scale, h = cell.height*scale, count = 0;
    int left = (screen.width-w*t->cols)/2, top = (screen.height-h*t->rows)/2;
    uint32_t *pixels = copy.contents;
    for (int y=0; y<h; y++) for (int x=0; x<w; x++)
        count += pixels[(top+y)*screen.width+left+x] != (0xFF000000|t->background);
    return count;
}

static void savedText(void) {
    Terminal t;
    terminalInit(&t,2,80);
    const char line[]="ab      A-long-printable-suffix\t\r\n\r\n";
    terminalFeed(&t,line,sizeof line-1);
    Line *saved=terminalHistoryLine(&t,-1);
    assert(saved && saved->packed && saved->packedCols<80);
    assert(cellCandidate(saved,'f'|('F'<<8)|('i'<<16)|('x'<<24),0));
    unichar text[80];
    int map[80];
    NSString *expected=[@"ab      A-long-printable-suffix" stringByPaddingToLength:80 withString:@" " startingAtIndex:0];
    assert(rowText(&t,-1,0,80,text,map,YES,YES)==80);
    assert([[NSString stringWithCharacters:text length:80] isEqualToString:expected]);
    for (int i=0; i<80; i++) assert(map[i]==i);
    assert(rowText(&t,-1,0,80,text,NULL,NO,NO)==80);
    assert([[NSString stringWithCharacters:text length:80] isEqualToString:expected]);

    // A blank in a batch still needs an encoded row when page allocation fails.
    t.failHistoryPages=true;
    const char batch[2048]="a\r\n\r\nb\r\n";
    terminalFeed(&t,batch,sizeof batch);
    Line *empty=terminalHistoryLine(&t,-1);
    assert(empty && !empty->pageOffset && empty->encoded==1);
    assert(terminalCell(&t,-2,0).chars[0]=='a' && !terminalCell(&t,-1,0).chars[0]);
    terminalFree(&t);
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc > 1) return answer();
    savedText();
    if (!MTLCreateSystemDefaultDevice()) return puts("No Metal device, typing not tested"), 0;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    [Prefs registerDefaults:@{@"HistoryRows":@(HistoryLimit),@"Meta":@YES}];
    method_exchangeImplementations(class_getInstanceMethod(CAMetalLayer.class,@selector(nextDrawable)),
        class_getInstanceMethod(CAMetalLayer.class,@selector(typingDrawable)));
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,640,300)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
    window.releasedWhenClosed = NO;
    TerminalView *view = [[TerminalView alloc] initWithFrame:NSMakeRect(0,0,640,300)];
    window.contentView = view;
    NSError *error = nil;
    if (![view startAt:NSTemporaryDirectory() profile:defaultProfile() error:&error]) return NSLog(@"%@",error), 1;
    [window makeFirstResponder:view];
    [view.session send:[NSString stringWithFormat:@"exec '%@' answer\r",NSBundle.mainBundle.executablePath]];
    expect(view,@"<","start");
    int empty = ink(view);
    assert(empty > 0);

    const NSEventModifierFlags shift = NSEventModifierFlagShift, control = NSEventModifierFlagControl, option = NSEventModifierFlagOption;
    const struct { const char *name; NSString *text, *plain; unsigned short code; NSEventModifierFlags flags; NSString *bytes; } keys[] = {
        {"a",@"a",@"a",0,0,@"61"},
        {"Shift-A",@"A",@"A",0,shift,@"41"},
        {"space",@" ",@" ",49,0,@"20"},
        {"Return",@"\r",@"\r",36,0,@"0d"},
        {"Shift-Return",@"\r",@"\r",36,shift,@"0d"},
        {"Tab",@"\t",@"\t",48,0,@"09"},
        {"Delete",@"\x7f",@"\x7f",51,0,@"7f"},
        {"Escape",@"\033",@"\033",53,0,@"1b"},
        {"Control-C",@"\003",@"c",8,control,@"03"},
        {"Control-Space",@"\0",@" ",49,control,@"00"},
        {"Up",@"\uF700",@"\uF700",126,NSEventModifierFlagNumericPad|NSEventModifierFlagFunction,@"1b5b41"},
        {"Option-Left",@"\uF702",@"\uF702",123,option|NSEventModifierFlagNumericPad|NSEventModifierFlagFunction,@"1b62"},
        {"Option-B",@"∫",@"b",11,option,@"1b62"},
        {"Page Up",@"\uF72C",@"\uF72C",116,NSEventModifierFlagFunction,@"1b5b357e"},
        {"F5",@"\uF708",@"\uF708",96,NSEventModifierFlagFunction,@"1b5b31357e"},
    };
    for (size_t i=0; i<sizeof keys/sizeof *keys; i++) {
        // A different answer first, so that no key passes on the one before it.
        [view insertText:@"é漢" replacementRange:NSMakeRange(NSNotFound,0)];
        expect(view,@"c3a9e6bca2<","insert é漢");
        press(view,keys[i].text,keys[i].plain,keys[i].code,keys[i].flags);
        expect(view,[keys[i].bytes stringByAppendingString:@"<"],keys[i].name);
    }
    // Command keys belong to the menus, so the shell gets no byte. é漢 is five bytes.
    int sent = 1;
    for (size_t i=0; i<sizeof keys/sizeof *keys; i++) sent += 5+keys[i].bytes.length/2;
    press(view,@"?",@"?",44,NSEventModifierFlagShift);
    expect(view,[NSString stringWithFormat:@"%d bytes<",sent],"count before Command-Return");
    press(view,@"\r",@"\r",36,NSEventModifierFlagCommand);
    press(view,@"?",@"?",44,NSEventModifierFlagShift);
    expect(view,[NSString stringWithFormat:@"%d bytes<",sent+1],"count after Command-Return");
    press(view,@"8",@"8",28,0);
    expect(view,@"38<","8");
    int three = ink(view);
    assert(three > 10 && three != empty);

    double times[100];
    for (int i=0; i<100; i++) {
        NSString *key = i%2 ? @"8" : @"1", *bytes = i%2 ? @"38<" : @"31<";
        double start = CACurrentMediaTime();
        press(view,key,key,i%2 ? 28 : 18,0);
        expect(view,bytes,"timed key");
        [view updateLayer];
        times[i] = (CACurrentMediaTime()-start)*1000;
    }
    qsort_b(times,100,sizeof *times,^(const void *a, const void *b) { double x=*(double *)a, y=*(double *)b; return (x>y)-(x<y); });
    assert(!window.visible && !window.keyWindow && !NSApp.active);
    printf("%zu keys passed, key to drawn frame median %.2f ms, p95 %.2f ms, window never shown\n",sizeof keys/sizeof *keys,times[50],times[95]);
    [view.session close];
    return 0;
}}
