// Parser-only counterpart to Throughput.c. No PTY, rendering or reply timing.
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

enum { Rows=29, Cols=104, History=4096, Block=256*64 };
enum { Plain, Color, UTF8, Wrap, Region, Edit, Repaint, Single, Tiny, Steady, TinyEdit,
       Byte, Redraw, Short, Medium, Styled, Varying, Cases };

static size_t fill(char data[Block], int kind, int phase) {
    static const char *prefix[] = {
        "", "\033[1;32mPASS\033[0m \033[34mfile.c\033[0m ", "café 日本語 Δοκιμή → "
    };
    if (kind==Edit) return sprintf(data,"\rworking %c\033[K",phase ? '|' : '-');
    if (kind==TinyEdit) return sprintf(data,"\r%c\033[K",phase ? '|' : '-');
    if (kind==Tiny) return snprintf(data,Block,"%c\r\n",phase ? 'A' : 'B');
    if (kind==Byte) return snprintf(data,Block,"%c",phase ? 'a' : 'b');
    if (kind==Redraw) return snprintf(data,Block,"\r%c",phase ? 'x' : 'y');
    if (kind==Short) return snprintf(data,Block,"%s\r\n",phase ? "abc" : "def");
    if (kind==Medium) return snprintf(data,Block,"%032d\r\n",phase);
    if (kind==Styled) return snprintf(data,Block,"\033[32m%s\033[0m\r\n",phase ? "RUN" : "END");
    if (kind==Varying) {
        int n = phase ? 60 : 1;
        return snprintf(data,Block,"%0*d\r\n%0*d\r\n",n,phase,94-n,!phase);
    }
    if (kind==Wrap) {
        for (int i=0; i<Block; i++) data[i]='!'+(i+phase)%88;
        return Block;
    }
    if (kind==Repaint) {
        size_t at = sprintf(data,"\033[H");
        for (int r=0; r<Rows; r++) {
            if (r) { data[at++]='\r'; data[at++]='\n'; }
            for (int i=0; i<Cols; i++) data[at++]='!'+(i+phase)%88;
        }
        return at;
    }
    const char *label = kind<=UTF8 ? prefix[kind] : "";
    size_t len = strlen(label);
    assert(len<=62);
    int lines = (kind==Single || kind==Steady) ? 1 : 256;
    for (int r=0; r<lines; r++) {
        char *p = data + 64*r;
        memcpy(p,label,len);
        memset(p+len,'A'+(r+phase)%26,62-len);
        memcpy(p+62,"\r\n",2);
    }
    return lines*64;
}

#ifdef GHOSTTY
#include <ghostty/vt.h>
#include <stdlib.h>
#define CHECK(call) do { if ((call)!=GHOSTTY_SUCCESS) abort(); } while (0)
static GhosttyTerminal t;
static void setup(void) {
    CHECK(ghostty_terminal_new(NULL,&t,Cols,Rows));
    size_t unlimited = SIZE_MAX, lines = History;
    CHECK(ghostty_terminal_set(t,GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,&unlimited));
    CHECK(ghostty_terminal_set(t,GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,&lines));
}
static void feed(const char *data, size_t n) { ghostty_terminal_vt_write(t,(const uint8_t *)data,n); }
static void closeTerminal(void) { ghostty_terminal_free(t); }
static uint32_t character(int col, int row) {
    GhosttyGridRef ref = {0};
    GhosttyPoint point = { .tag=GHOSTTY_POINT_TAG_ACTIVE, .value={.coordinate={.x=col,.y=row}} };
    CHECK(ghostty_terminal_grid_ref(t,point,&ref));
    uint32_t text[8] = {0};
    size_t n;
    CHECK(ghostty_grid_ref_graphemes(&ref,text,8,&n));
    if (n>1) abort(); // These fixtures have no combining characters.
    return text[0];
}
static void position(uint16_t pos[2]) {
    CHECK(ghostty_terminal_get(t,GHOSTTY_TERMINAL_DATA_CURSOR_X,&pos[0]));
    CHECK(ghostty_terminal_get(t,GHOSTTY_TERMINAL_DATA_CURSOR_Y,&pos[1]));
}
#else
#include "Terminal.h"
static Terminal t;
static void setup(void) {
    _Static_assert(HistoryLimit==History,"Match both history limits");
    terminalInit(&t,Rows,Cols);
}
static void feed(const char *data, size_t n) { terminalFeed(&t,data,n); }
static void closeTerminal(void) { terminalFree(&t); }
static uint32_t character(int col, int row) { return terminalCell(&t,row,col).chars[0]; }
static void position(uint16_t pos[2]) {
    VTermPos cursor;
    vterm_state_get_cursorpos(t.state,&cursor);
    pos[0]=cursor.col;
    pos[1]=cursor.row;
}
#endif

// Only compare visible text and cursor. An empty or continuation cell displays as a space.
static int snapshot(FILE *out) {
    uint16_t pos[2];
    position(pos);
    if (pos[0]>=Cols || pos[1]>=Rows) return 0;
    uint32_t grid[Rows][Cols];
    for (int r=0; r<Rows; r++) for (int c=0; c<Cols; c++) {
        uint32_t ch = character(c,r);
        grid[r][c] = (!ch || ch==UINT32_MAX) ? ' ' : ch;
    }
    return fwrite(pos,sizeof pos,1,out) && fwrite(grid,sizeof grid,1,out);
}

static int streams(FILE *out) {
    const int counts[Cases] = {512,256,256,256,256,32768,1024,8192,8192,8192,8192,
                               8192,8192,8192,8192,8192,8192};
    for (int k=0; k<Cases; k++) {
        char a[2][Block];
        size_t n = fill(a[0],k,0);
        if (fill(a[1],k,1)!=n) return 1;
        setup();
        if (k==Region) {
            const char region[] = "\033[6;23r\033[6;1H";
            feed(region,sizeof region-1);
        }
        int warmup = k==Varying ? 2100 : (k==Tiny || k==Steady || (k>=Short && k<=Styled)) ? 4200 : 32;
        for (int i=0; i<warmup; i++) feed(a[i%2],n);
        if (!snapshot(out)) return 1;
        uint64_t cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID);
        uint64_t wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        // Change both widths after each turn through history, keeping the call size fixed.
        if (k==Varying) {
            for (int i=0; i<counts[k]; i++) feed(a[(i/(History/2))%2],n);
        } else {
            for (int i=0; i<counts[k]; i++) feed(a[i%2],n);
        }
        wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-wall;
        cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)-cpu;
        if (!snapshot(out)) return 1;
        printf("%d %zu %d %.6f %.6f\n",k,n,counts[k],wall/1e6,cpu/1e6);
        closeTerminal();
    }
    struct rusage usage;
    if (getrusage(RUSAGE_SELF,&usage)) return 1;
    printf("peak %ld\n",usage.ru_maxrss);
    return 0;
}

int main(int argc, char **argv) {
    if (argc==3 && !strcmp(argv[1],"--rows")) {
        FILE *out = fopen(argv[2],"wbx");
        if (!out) return 1;
        int result = streams(out);
        return fclose(out) ? 1 : result;
    }
    if (argc!=1) return 2;
    char block[Block];
    double total = 0;
    for (int k=0; k<3; k++) {
        fill(block,k,0);
        setup();
        for (int i=0; i<32; i++) feed(block,sizeof block);
        int blocks = 7*(128>>k);
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int i=0; i<10*blocks; i++) feed(block,sizeof block);
        double ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start)*1e-6/10;
        total += ms;
        printf("%g MiB in %.3f ms\n",blocks/64.0,ms);
        closeTerminal();
    }
    printf("24.5 MiB parser total %.3f ms\n",total);
}
