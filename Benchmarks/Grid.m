// Measure CPU grid assembly without presenting a drawable or opening a window.
#import "Renderer.h"
#import <Metal/Metal.h>
#include <sys/resource.h>
#include <time.h>

@interface Offscreen : CAMetalLayer
@property NSUInteger draws;
@end
@implementation Offscreen
- (id<CAMetalDrawable>)nextDrawable { self.draws++; return nil; }
@end

static void feed(Terminal *t, const char *s) { terminalFeed(t,s,strlen(s)); }

int main(int argc, char **argv) { @autoreleasepool {
    char *end = NULL;
    long repeats = argc > 1 ? strtol(argv[1],&end,10) : 300;
    if (argc > 2 || (end && *end) || repeats < 1 || repeats > 10000) return 2;
    Offscreen *layer = [Offscreen layer];
    NSError *error = nil;
    Renderer *renderer = [[Renderer alloc] initWithLayer:layer error:&error];
    if (!renderer) return NSLog(@"%@",error), 1;
    renderer.fontName = @"Menlo";
    [renderer setFontSize:13 scale:1];
    const char *labels[] = { "empty", "log", "dense", "color", "unicode", "history", "selection",
                             "edit", "scroll", "repaint", "history-step", "history-half", "history-page" };
    int dimensions[][2] = { {24,80}, {48,164}, {92,240} };
    for (int j=0; j<3; j++) for (int k=0; k<sizeof labels/sizeof *labels; k++) @autoreleasepool {
        int rows=dimensions[j][0], cols=dimensions[j][1];
        Terminal t;
        terminalInit(&t,rows,cols);
        layer.drawableSize = CGSizeMake(renderer.cellSize.width*cols,renderer.cellSize.height*rows);
        char row[256];
        for (int c=0; c<=cols; c++) row[c] = '!' + c%88;
        int pages = k>=10 ? 3 : k==5 ? 2 : 1;
        for (int r=0; k && r<rows*pages; r++) {
            if (r) feed(&t,"\r\n");
            if (k==3) feed(&t,"\033[38;5;82;48;5;17m");
            if (k==4) feed(&t,"版面 café 界 😀 \033[1m見出し\033[0m");
            else terminalFeed(&t,row,k==2 ? cols : 12 + (r*7)%59);
            if (k==3) feed(&t,"\033[0m");
        }
        int offset = pages>1 ? rows : 0;
        assert(t.history>=(pages-1)*rows);
        int direction = 1;
        NSRange selection = k==6 ? NSMakeRange(HistoryLimit*cols+4,cols*5) : NSMakeRange(0,0);
        int n = MAX(1, repeats*4096/(rows*cols));
        NSUInteger start = layer.draws;
        for (int i=0; i<4; i++) [renderer draw:&t offset:offset selection:selection focused:YES];
        uint64_t cpu=clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID), wall=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int i=0; i<n; i++) {
            // Include parsing in moving cases. Change the displayed text every frame.
            if (k==7) feed(&t,i%2 ? "\rworking |\033[K" : "\rworking -\033[K");
            if (k==8) {
                feed(&t,"\r\n");
                terminalFeed(&t,row+i%2,12+(i*7)%59);
            }
            if (k==9) {
                feed(&t,"\033[H");
                for (int r=0; r<rows; r++) {
                    if (r) feed(&t,"\r\n");
                    terminalFeed(&t,row+i%2,cols);
                }
            }
            // Traverse saved lines in both directions or alternate between two viewports.
            if (k==10) {
                offset += direction;
                if (offset==2*rows || offset==rows) direction = -direction;
            }
            if (k==11 || k==12) offset = rows + (i%2 ? 0 : k==11 ? rows/2 : rows);
            [renderer draw:&t offset:offset selection:selection focused:YES];
        }
        wall=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-wall;
        cpu=clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)-cpu;
        assert(layer.draws-start == n+4);
        printf("grid,%d,%d,%s,%d,%.3f,%.3f\n",rows,cols,labels[k],n,wall/1e3/n,cpu/1e3/n);
        terminalFree(&t);
    }
    struct rusage usage;
    if (getrusage(RUSAGE_SELF,&usage)) return 1;
    printf("peak,%ld\n",usage.ru_maxrss);
}}
