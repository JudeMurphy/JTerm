// Draws without a window and reads the pixels back.
#import "Renderer.h"
#import <Metal/Metal.h>

static size_t visits;
#define terminalCell(...) (visits++, terminalCell(__VA_ARGS__))
#import "../Renderer.m"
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
}}
