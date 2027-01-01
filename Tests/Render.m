// Draws without a window and reads the pixels back.
#import "Renderer.h"
#import <Metal/Metal.h>

static size_t visits;
static BOOL forceFull;
#define terminalCell(...) (visits++, terminalCell(__VA_ARGS__))
#define vterm_screen_row_stamp(...) (forceFull ? 0 : vterm_screen_row_stamp(__VA_ARGS__))
#define vterm_screen_matching_rows(...) (forceFull ? 0 : vterm_screen_matching_rows(__VA_ARGS__))
#define vterm_screen_blank_start(...) (forceFull ? INT_MAX : vterm_screen_blank_start(__VA_ARGS__))
#define terminalAsciiRow(...) (forceFull ? NULL : terminalAsciiRow(__VA_ARGS__))
#import "../Renderer.m"
#undef terminalAsciiRow
#undef vterm_screen_blank_start
#undef vterm_screen_matching_rows
#undef vterm_screen_row_stamp
#undef terminalCell

static id<CAMetalDrawable> last;
@interface Screen : CAMetalLayer @end
@implementation Screen
- (id<CAMetalDrawable>)nextDrawable { return last = [super nextDrawable]; }
@end

static uint32_t *pixels(Renderer *renderer) {
    id<MTLTexture> texture = last.texture;
    size_t row = texture.width*4;
    static id<MTLBuffer> buffer;
    buffer = [texture.device newBufferWithLength:row*texture.height options:MTLResourceStorageModeShared];
    // Metal only keeps the order within one queue, so copy on the renderer's own.
    id<MTLCommandBuffer> cmd = [[renderer valueForKey:@"_queue"] commandBuffer];
    id<MTLBlitCommandEncoder> copy = [cmd blitCommandEncoder];
    [copy copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
        sourceSize:MTLSizeMake(texture.width,texture.height,1) toBuffer:buffer destinationOffset:0
        destinationBytesPerRow:row destinationBytesPerImage:row*texture.height];
    [copy endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    assert(cmd.status == MTLCommandBufferStatusCompleted);
    return buffer.contents;
}

static size_t compareSelection(Renderer *renderer, Renderer *full, Terminal *t, int offset, BOOL focus,
                               NSRange selection) {
    @autoreleasepool {
        visits = 0;
        [renderer draw:t offset:offset selection:selection focused:focus];
        size_t work = visits;
        NSUInteger length = last.texture.width * last.texture.height * 4;
        assert(length);
        NSData *actual = [NSData dataWithBytes:pixels(renderer) length:length];
        forceFull = YES;
        [full draw:t offset:offset selection:selection focused:focus];
        forceFull = NO;
        assert(visits-work == (size_t)t->rows*t->cols);
        assert(length == last.texture.width * last.texture.height * 4);
        assert(!memcmp(actual.bytes,pixels(full),length));
        return work;
    }
}

static size_t compareFrame(Renderer *renderer, Renderer *full, Terminal *t, int offset, BOOL focus) {
    return compareSelection(renderer,full,t,offset,focus,NSMakeRange(0,0));
}

int main(void) { @autoreleasepool {
    if (!MTLCreateSystemDefaultDevice()) return puts("No Metal device, drawing not tested"), 0;
    NSError *error = nil;
    Screen *layer = [Screen layer];
    Renderer *renderer = [[Renderer alloc] initWithLayer:layer error:&error];
    if (!renderer) return NSLog(@"%@",error), 1;
    layer.framebufferOnly = NO;
    renderer.fontName = @"Menlo";
    [renderer setFontSize:13 scale:1];
    int w = renderer.cellSize.width, h = renderer.cellSize.height;
    Terminal t;
    terminalInit(&t,4,10);
    // Row 0 red paper, row 1 underlined, row 2 a letter, then a bar cursor in row 3.
    const char *text = "\033[48;2;255;0;0m          \033[0m\r\n\033[4;38;2;0;255;0m  \033[0m\r\nM\r\n\033[5 q";
    terminalFeed(&t,text,strlen(text));
    // Sizes on both sides of a multiple of 16: every edge pixel must be painted.
    for (int extra = 0; extra < 17; extra++) @autoreleasepool {
        int W = w*10+16+extra, H = h*4+16+extra;
        layer.drawableSize = CGSizeMake(W,H);
        [renderer draw:&t offset:0 selection:NSMakeRange((HistoryLimit+2)*10+5,1) focused:YES];
        uint32_t *p = pixels(renderer), background = 0xFF000000|t.background;
        int left = (W-w*10)/2, top = (H-h*4)/2, letter = 0;
        #define AT(x,y) p[(top+(y))*W+left+(x)]
        for (int x=0; x<W; x++) assert(p[x] == background && p[(H-1)*W+x] == background);
        for (int y=0; y<H; y++) assert(p[y*W] == background && p[y*W+W-1] == background);
        for (int y=0; y<h; y++) for (int x=0; x<w*10; x++) assert(AT(x,y) == 0xFFFF0000);
        assert(AT(-1,0) == background && AT(w*10,0) == background && AT(0,-1) == background);
        assert(AT(0,h*2-3) == 0xFF00FF00 && AT(w*2-1,h*2-4) == 0xFF00FF00 && AT(0,h*2-1) == background);
        for (int y=h*2; y<h*3; y++) for (int x=0; x<w; x++) letter += AT(x,y) != background;
        assert(letter > 10);
        assert(AT(w*5,h*2) == (0xFF000000|t.selection) && AT(w*6,h*2) == background);
        assert(AT(0,h*3) == (0xFF000000|t.cursor) && AT(2,h*4-1) == (0xFF000000|t.cursor) && AT(3,h*3) == background);
    }
    terminalFree(&t);
    puts("17 drawn sizes passed");

    // Three erased tails with different backgrounds, then a cursor inside a blank row.
    terminalInit(&t,4,10);
    const char *erase = "\033[2J\033[H\033[48;2;255;0;0m\033[K\033[0m"
                        "\033[2;2H\033[48;2;0;0;255m\033[K\033[0m\033[4;5H\033[5 q";
    terminalFeed(&t,erase,strlen(erase));
    layer.drawableSize = CGSizeMake(w*10,h*4);
    visits = 0;
    [renderer draw:&t offset:0 selection:NSMakeRange(0,0) focused:YES];
    uint32_t *frame = pixels(renderer);
    assert(frame[w*10-1] == 0xFFFF0000);
    assert(frame[w*10*h] == (0xFF000000|t.background));
    assert(frame[w*10*(h+1)-1] == 0xFF0000FF);
    assert(frame[w*10*h*3+4*w] == (0xFF000000|t.cursor));
    assert(frame[w*10*h*3+5*w] == (0xFF000000|t.background));
    terminalFree(&t);
    if (visits > 14) return fprintf(stderr,"Revisited erased cells: %zu reads, expected at most 14\n",visits),1;
    puts("Erased row colors, cursor and cell count passed");

    Renderer *full = [[Renderer alloc] initWithLayer:layer error:&error];
    assert(full);
    full.fontName = renderer.fontName;
    [full setFontSize:13 scale:1];
    terminalInit(&t,4,10);
    const char *lines = "0123456789\r\nabcdefghij\r\nABCDEFGHIJ\r\n0123456789";
    terminalFeed(&t,lines,strlen(lines));
    for (int i=0; i<3; i++) compareFrame(renderer,full,&t,0,NO);
    size_t same = compareFrame(renderer,full,&t,0,NO);
    const char *next = "\r\nnew output";
    terminalFeed(&t,next,strlen(next));
    size_t scroll = compareFrame(renderer,full,&t,0,NO);
    if (same || scroll > 10)
        return fprintf(stderr,"Cell reads on identical frame: %zu, one-row scroll: %zu\n",same,scroll),1;
    size_t selected = compareSelection(renderer,full,&t,0,NO,NSMakeRange(HistoryLimit*10+8,5));
    if (selected > 20)
        return fprintf(stderr,"Read %zu cells for a selection across two rows\n",selected),1;
    const char *repaint = "\033[H9876543210\r\njihgfedcba\r\nJIHGFEDCBA\r\n9876543210";
    terminalFeed(&t,repaint,strlen(repaint));
    size_t repainted = compareFrame(renderer,full,&t,0,YES);
    if (repainted) return fprintf(stderr,"Converted %zu cells for four cached ASCII rows\n",repainted),1;
    // Cells that a tab skips stay in the compact row.
    for (int i=0; i<3; i++) compareFrame(renderer,full,&t,0,NO);
    const char *gap = "\033[H\033[2K12\t34";
    terminalFeed(&t,gap,strlen(gap));
    size_t skipped = compareFrame(renderer,full,&t,0,NO);
    if (skipped) return fprintf(stderr,"Converted %zu cells for a row with a tab\n",skipped),1;
    // A second grid can have the same byte count but cover fewer rows.
    Terminal wide;
    terminalInit(&wide,2,20);
    for (int i=0; i<3; i++) compareFrame(renderer,full,&t,0,NO);
    for (int i=0; i<3; i++) compareFrame(renderer,full,&wide,0,NO);
    compareFrame(renderer,full,&t,0,NO);
    terminalFree(&wide);
    // A cursor on the first erased cell must not be copied across the tail.
    Terminal cursorTail;
    terminalInit(&cursorTail,4,10);
    const char *tail[] = { "\033[2J\033[H\033[31mA\033[0m", "\033[9G\033[5 q" };
    for (int i=0; i<2; i++) {
        terminalFeed(&cursorTail,tail[i],strlen(tail[i]));
        size_t reads = compareFrame(renderer,full,&cursorTail,0,YES);
        if (reads > 5) return fprintf(stderr,"Read %zu cells including an erased cursor row\n",reads),1;
    }
    terminalFree(&cursorTail);

    Terminal saved;
    terminalInit(&saved,4,10);
    const char *history = "\033[31m0\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9\033[m";
    terminalFeed(&saved,history,strlen(history));
    for (int i=0; i<3; i++) compareFrame(renderer,full,&saved,4,YES);
    assert(compareFrame(renderer,full,&saved,4,YES)==0);
    assert(compareFrame(renderer,full,&saved,5,YES)==10);
    assert(compareFrame(renderer,full,&saved,4,YES)<=10);
    compareSelection(renderer,full,&saved,4,YES,NSMakeRange((HistoryLimit-3)*10,11));
    compareFrame(renderer,full,&saved,4,YES);
    compareFrame(renderer,full,&saved,2,YES);
    VTermColor accent;
    vterm_color_rgb(&accent,30,40,50);
    vterm_state_set_palette_color(saved.state,1,&accent);
    compareFrame(renderer,full,&saved,4,YES);
    terminalFeed(&saved,next,strlen(next));
    compareFrame(renderer,full,&saved,4,YES);
    terminalFree(&saved);

    terminalInit(&saved,4,10);
    const char *plainHistory = "AB\r\nABC\r\nABCD\r\nABCDE\r\nABCDEF\r\nABCDEFG\r\nABCDEFGH\r\nABCDEFGHI";
    terminalFeed(&saved,plainHistory,strlen(plainHistory));
    compareFrame(renderer,full,&saved,0,NO); // Warm the glyphs without touching history.
    assert(compareFrame(renderer,full,&saved,4,NO)==0);
    NSRange selectedRows = NSMakeRange((HistoryLimit-4)*10+3,27);
    assert(compareSelection(renderer,full,&saved,4,YES,selectedRows)==0);
    terminalFree(&saved);

    terminalInit(&saved,4,10);
    terminalFeed(&saved,"\r\n\r\n\r\n",6);
    const char batch[2048] = "A\r\nBB\r\n\033[32mC\033[m\r\n界\r\nE\r\nF\r\nG\r\nH\r\n";
    terminalFeed(&saved,batch,sizeof batch);
    VTermScreenCell style;
    int used;
    assert(terminalHistoryLine(&saved,-4)->encoded==2);
    assert(terminalAsciiRow(&saved,-4,&used,&style) && used==2);
    assert(!terminalAsciiRow(&saved,-3,&used,&style) && !terminalAsciiRow(&saved,-2,&used,&style));
    compareFrame(renderer,full,&saved,4,NO);
    for (int i=0; i<3; i++) compareFrame(renderer,full,&saved,0,NO);
    const char *editBelow = "\033[4;1HZ\033[1;3H";
    terminalFeed(&saved,editBelow,strlen(editBelow));
    compareFrame(renderer,full,&saved,0,YES);
    terminalFree(&saved);
    const char *changes[] = {
        "\033[2;2H\033[31mz", "\033[5 q\033[3;4H", "\033[?5h", "\033[?5l", "\033[2;2H\033[K",
        "\033[3;1H\033[4h+\033[4l", "\033[?1049hother", "\033[?1049l", "\033[1;1H界🍏",
        "\033[2;4r\033[4;1H\r\nscroll", "\033[r\033[1;1H\033[31mred"
    };
    for (size_t i=0; i<sizeof changes/sizeof *changes; i++) {
        terminalFeed(&t,changes[i],strlen(changes[i]));
        compareFrame(renderer,full,&t,0,YES);
    }
    VTermColor color;
    vterm_color_rgb(&color,3,200,4);
    vterm_state_set_palette_color(t.state,1,&color);
    compareFrame(renderer,full,&t,0,NO);
    t.background = 0x24384C;
    t.foreground = 0xFFF888;
    compareFrame(renderer,full,&t,0,NO);
    compareSelection(renderer,full,&t,0,YES,NSMakeRange(HistoryLimit*10,20));
    compareFrame(renderer,full,&t,1,YES);
    compareFrame(renderer,full,&t,0,NO);
    [renderer setFontSize:13 scale:1];
    compareFrame(renderer,full,&t,0,NO);
    terminalResize(&t,5,8);
    compareFrame(renderer,full,&t,0,YES);
    terminalFree(&t);
    puts("Reused rows match full draws through edits, scrolling, palette changes and resize");

    // A new tab finds the glyphs of the others. Two tabs that need more than fits get a larger set.
    Terminal tabs[2];
    for (int i=0; i<2; i++) {
        terminalInit(&tabs[i],40,100);
        layer.drawableSize = CGSizeMake(w*100,h*40);
        terminalFeed(&tabs[i],"tab text",8);
    }
    compareFrame(renderer,full,&tabs[0],0,NO);
    Renderer *opened = [[Renderer alloc] initWithLayer:layer error:&error];
    opened.fontName = renderer.fontName;
    [opened setFontSize:13 scale:1];
    size_t missed = compareFrame(opened,full,&tabs[1],0,NO);
    if (missed) return fprintf(stderr,"A new tab drew %zu known cells again\n",missed),1;
    for (int i=0; i<3; i++) compareFrame(opened,full,&tabs[1],0,NO);
    Atlas *atlas = [renderer valueForKey:@"_atlas"];
    uint64_t version = atlas->version;
    for (int i=0; i<2; i++) for (int c=0; c<2000; c++) {
        unichar glyph = 0x4e00 + i*2000 + c;
        const char *bytes = [NSString stringWithCharacters:&glyph length:1].UTF8String;
        if (!c) terminalFeed(&tabs[i],"\033[H",3);
        terminalFeed(&tabs[i],bytes,strlen(bytes));
    }
    Renderer *both[] = {renderer,opened};
    for (int i=0; i<12; i++) {
        if (i == 6) version = atlas->version;
        compareFrame(both[i%2],full,&tabs[i%2],0,NO);
    }
    assert(atlas->version == version && atlas->texture.width <= 4096);
    // The rows drawn before the glyphs started anew are not reused.
    [opened resetAtlasForCells:0];
    compareFrame(renderer,full,&tabs[0],0,NO);
    compareFrame(opened,full,&tabs[1],0,NO);
    [opened setFontSize:14 scale:1];
    assert([opened valueForKey:@"_atlas"] != atlas && [renderer valueForKey:@"_atlas"] == atlas);
    for (int i=0; i<2; i++) terminalFree(&tabs[i]);
    puts("Tabs with one font share their glyphs");
}}
