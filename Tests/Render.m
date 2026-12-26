// Draws without a window and reads the pixels back.
#import "Renderer.h"
#import <Metal/Metal.h>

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
    puts("17 drawn sizes passed");
}}
