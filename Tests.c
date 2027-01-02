#include "Terminal.h"
#include "vterm_internal.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

extern size_t ascii_run(const char *, size_t);
#define FEED(s) terminalFeed(&t, s, sizeof(s)-1)
static Terminal t;

static void sameScreen(Terminal *a, Terminal *b) {
    VTermPos p,q;
    vterm_state_get_cursorpos(a->state,&p);
    vterm_state_get_cursorpos(b->state,&q);
    assert(p.row==q.row && p.col==q.col && a->offset==b->offset);
    assert(a->history==b->history && a->scrolled==b->scrolled && a->alternate==b->alternate);
    for (int row=0; row<a->rows; row++)
        assert(vterm_state_get_lineinfo(a->state,row)->continuation==vterm_state_get_lineinfo(b->state,row)->continuation);
    // Backwards, since a saved row that keeps its style would give it to the next one, as in the original.
    for (int row=a->rows-1; row>=-a->history; row--) for (int col=0; col<a->cols; col++) {
        VTermScreenCell x=terminalCell(a,row,col), y=terminalCell(b,row,col);
        int blank = vterm_screen_blank_start(a->screen,row);
        if (col >= blank) {
            VTermScreenCell first = terminalCell(a,row,blank);
            assert(!x.chars[0] && x.width == 1);
            assert(!memcmp(&x.attrs,&first.attrs,sizeof x.attrs));
            assert(vterm_color_is_equal(&x.fg,&first.fg) && vterm_color_is_equal(&x.bg,&first.bg));
        }
        for (int j=0; j<VTERM_MAX_CHARS_PER_CELL; j++) {
            assert(x.chars[j]==y.chars[j]);
            if (!x.chars[j] || x.chars[j]==UINT32_MAX) break;
        }
        assert(x.width==y.width && !memcmp(&x.attrs,&y.attrs,sizeof x.attrs));
        assert(vterm_color_is_equal(&x.fg,&y.fg) && vterm_color_is_equal(&x.bg,&y.bg));
    }
}

static void prefixTest(void) {
    extern size_t scan_rows(const char *, size_t, size_t, size_t, bool, size_t (*)[1025]);
    size_t offsets[1025];
    // Cross every SIMD lane with CR, including a split pair, empty row and short tail.
    for (int i=0; i<64; i++) {
        char block[128];
        memset(block, 'a', sizeof block);
        memcpy(block+i,"\r\n\r\nxyz\r\n",9);
        block[i+9] = 1;
        assert(scan_rows(block,sizeof block,64,4,true,&offsets)==3);
        assert(offsets[1]==i+2 && offsets[2]==i+4 && offsets[3]==i+9);
        assert(scan_rows(block,i+1,64,4,false,&offsets)==0);
        assert(scan_rows(block,i+2,64,4,false,&offsets)==1);
    }
    char dense[3075];
    for (int i=0; i<1025; i++) memcpy(dense+3*i,"x\r\n",3);
    assert(scan_rows(dense,sizeof dense,80,24,true,&offsets)==1024);
    for (int i=0; i<=1024; i++) assert(offsets[i]==3*i);
    // A full plain row, a styled row, then a row that needs a wrap.
    for (int cols=3; cols<=257; cols++) {
        char mixed[600];
        int len = snprintf(mixed,sizeof mixed,"%0*d\r\n\033[31mR\033[0m\r\n%0*d\r\n",cols,1,cols+1,2);
        int start = len-cols-3;
        assert(scan_rows(mixed,len,cols,4,false,&offsets)==2);
        assert(offsets[1]==cols+2 && offsets[2]==start);
        assert(scan_rows(mixed,len,cols,4,true,&offsets)==4);
        assert(offsets[3]==((1ull<<63)|(start+cols)) && offsets[4]==len);
    }
    // Reused labels must match at every byte, including the overlap of
    // the first and last words. Incomplete copies must stop the scan.
    for (int width=1; width<=40; width++) {
        char pair[128];
        int len=snprintf(pair,sizeof pair,"\033[32m%0*d\033[m x\r\n",width,0);
        memcpy(pair+len,pair,len);
        assert(scan_rows(pair,2*len,64,4,true,&offsets)==2);
        for (int i=0; i<len-4; i++) {
            assert(scan_rows(pair,len+i,64,4,true,&offsets)==1);
            char save=pair[len+i];
            pair[len+i]=1;
            assert(scan_rows(pair,2*len,64,4,true,&offsets)==1);
            pair[len+i]=save;
        }
    }
    // Same label, different suffix. A changed reset must end the batch even
    // when its length is unchanged. Count the columns of the label and no SGR.
    const char data[] = "\033[32m界\033[0m a\r\n\033[32m界\033[0m bb\r\n\033[32m界\033[1m c\r\n";
    assert(scan_rows(data,sizeof data-1,5,2,false,&offsets)==2);
    assert(scan_rows(data,sizeof data-1,4,2,false,&offsets)==1);
    assert(scan_rows(data,offsets[1]+5,7,2,true,&offsets)==1);
    // The second line has one row more, which starts at its last letter.
    assert(scan_rows(data,sizeof data-1,4,2,true,&offsets)==3);
    assert(offsets[2]>>63 && data[offsets[2]<<1>>1]=='b' && offsets[3]==offsets[2]-(1ull<<63)+3);
    const char colors[] = "\033[33ma\033[m\r\n\033[1mb\033[0m\r\n\033[00mc\r\n\033[001m\r\n";
    assert(scan_rows(colors,sizeof colors-1,3,2,false,&offsets)==3);
    assert(scan_rows(colors,sizeof colors-1,1,2,true,&offsets)==0);
    // One character that fills the row leaves a pending wrap behind.
    assert(scan_rows("界\r\n",5,2,2,true,&offsets)==0 && scan_rows("ab\r\n",4,2,2,true,&offsets)==0);
    assert(scan_rows("界a\r\n",6,3,2,true,&offsets)==1 && scan_rows("か\xe3\x82\x99\r\n",8,4,2,true,&offsets)==0);
    const char invalid[] = "\033[1234mx\033[m\r\n";
    assert(scan_rows(invalid,sizeof invalid-1,8,2,true,&offsets)==0);
    // Too long for its value, a surrogate, past the last character, cut off
    static const char *broken[] = {"a\xe0\x80\xaf\r\n","a\xf0\x82\x82\xac\r\n","a\xed\xa0\x80\r\n","a\xf4\x90\x80\x80\r\n","a\xe2\x94\r\n","a\xc3"};
    for (int i=0; i<6; i++) assert(scan_rows(broken[i],strlen(broken[i]),20,2,true,&offsets)==0);
    // The scanner counts these without asking for their width.
    extern int vterm_unicode_columns(uint32_t);
    for (uint32_t c=0x2500; c<0x25a0; c++) assert(vterm_unicode_columns(c)==1);
    // A saved row has at most 65,535 bytes.
    static char wide[65600] = "é"; // Two bytes, one column
    memset(wide+2,'x',sizeof wide-4);
    memcpy(wide+sizeof wide-2,"\r\n",2);
    assert(scan_rows(wide+2,sizeof wide-2,65535,2,true,&offsets)==2 && scan_rows(wide,sizeof wide,65535,2,true,&offsets)==0);
}

static int countDamage(VTermRect rect, void *user) {
    ++*(int *)user;
    return 1;
}

static void wrappedRun(void) {
    terminalInit(&t,4,16);
    FEED("1234567890123456");
    int damage=0;
    const VTermScreenCallbacks cb={.damage=countDamage};
    vterm_screen_set_callbacks(t.screen,&cb,&damage);
    vterm_screen_set_damage_merge(t.screen,VTERM_DAMAGE_CELL);
    FEED("abcdefghijklmnop");
    assert(vterm_state_get_lineinfo(t.state,1)->continuation);
    for (int i=0;i<16;i++) assert(terminalCell(&t,1,i).chars[0]=='a'+i);
#ifndef M4TERM_REFERENCE
    assert(damage==1);
#endif
    FEED("xy\xcc\x81\033[2b");
    assert(terminalCell(&t,2,1).chars[1]==0x301 && terminalCell(&t,2,3).chars[0]=='y');
    terminalFree(&t);
}

static int countMove(VTermRect dest, VTermRect src, void *user) {
    ++*(int *)user;
    return 1;
}

static void wrappedHistory(void) {
    Terminal original;
    char data[4096];
    for (int i=0; i<sizeof data; i++) data[i]=' '+(i*17)%95;
    terminalInit(&t,8,80);
    terminalInit(&original,8,80);
    // Alternate partial tails and exact boundaries. Repeated text alone
    // would hide a misplaced history row after the final partial wrap.
    for (int i=0; i<6; i++) {
        size_t n = i%2 ? 3904 : sizeof data;
        terminalFeed(&t,data,n);
        vterm_input_write(original.vt,data,n);
        sameScreen(&t,&original);
    }
    FEED("\033[2b");
    vterm_input_write(original.vt,"\033[2b",4);
    terminalResize(&t,12,60);
    terminalResize(&original,12,60);
    sameScreen(&t,&original);
    terminalFree(&original);
    terminalFree(&t);
}

static void regionBatch(void) {
    Terminal original;
    terminalInit(&t,8,80);
    terminalInit(&original,8,80);
    int moves=0;
    const VTermScreenCallbacks cb={.moverect=countMove};
    vterm_screen_set_callbacks(t.screen,&cb,&moves);
    const char setup[]="above\033[8;1Hbelow\033[2;7r\033[7;1H";
    terminalFeed(&t,setup,sizeof setup-1);
    vterm_input_write(original.vt,setup,sizeof setup-1);
    char data[4096];
    size_t n=0;
    for(int i=0;i<128;i++) n+=sprintf(data+n,"\033[32mrow %03d\033[0m\r\n",i);
    terminalFeed(&t,data,n);
    vterm_input_write(original.vt,data,n);
    sameScreen(&t,&original);
#ifndef M4TERM_REFERENCE
    assert(moves>0 && moves<=6);
#endif
    terminalFree(&original);
    terminalFree(&t);
}

static void batchTests(void) {
    static Terminal original;
    terminalInit(&t,7,80);
    terminalInit(&original,7,80);
    t.limit=original.limit=153;
    char buf[65536];
    // Color bytes exceed the width even when the cells fit. Exercise both
    // sides of the wrap boundary, an obscured span and a split reset.
    for (int width=79; width<=81; width++) {
        size_t size = 0;
        for (int j=0; j<240; j++)
            size+=sprintf(buf+size,"\033[38;2;128;80;28m%0*d\033[0m\033[008mX\033[0m\r\n",width-1,j);
        terminalFeed(&t,buf,size-3);
        terminalFeed(&t,buf+size-3,3);
        vterm_input_write(original.vt,buf,size);
        vterm_screen_flush_damage(original.screen);
        sameScreen(&t,&original);
#ifndef M4TERM_REFERENCE
        if (width==79) assert(terminalHistoryLine(&t,-2)->encoded>80);
#endif
    }
    const char *modes[]={"", "\033[32m", "\033[0m\033[2;5r", "\033[r\033[?1049h", "\033[?1049l", ""};
    for (int i=0; i<6; i++) {
        size_t n=snprintf(buf,sizeof buf,"%s\033[7;1Hoverwritten\r",modes[i]);
        for (int j=0; j<1200; j++)
            n+=snprintf(buf+n,sizeof buf-n,"%d:%04d \033[1;32m✓\033[0m 日本 e\xcc\x81 😀\r\n",i,j);
        assert(n < sizeof buf);
        terminalFeed(&t,buf,n);
        vterm_input_write(original.vt,buf,n);
        vterm_screen_flush_damage(original.screen);
        sameScreen(&t,&original);
#ifndef M4TERM_REFERENCE
        if (!i) assert(t.decoded);
#endif
        t.offset=original.offset=2;
    }
    // Resume after control lines, preserve empty rows and the last glyph for REP.
    size_t n=0;
    for (int i=0; i<600; i++) {
        if (i%137==0) n+=sprintf(buf+n,"\033[2Kcontrol\r\n");
        else if (i%5==0) n+=sprintf(buf+n,"\r\n");
        else n+=sprintf(buf+n,"%d \033[8mhidden\033[0m 界 e\xcc\x81 Z\r\n",i);
    }
    for (int i=0; i<16; i++) n+=sprintf(buf+n,"\r\n");
    n+=sprintf(buf+n,"\033[3b");
    terminalFeed(&t,buf,n);
    vterm_input_write(original.vt,buf,n);
    sameScreen(&t,&original);
    assert(terminalCell(&t,6,2).chars[0]=='Z');
#ifndef M4TERM_REFERENCE
    int encodedBlanks=0;
    for (int i=0; i<t.limit; i++) if (t.lines[i].encoded==1) encodedBlanks++;
    assert(encodedBlanks);
#endif
    terminalResize(&t,43,85);
    terminalResize(&original,43,85);
    sameScreen(&t,&original);
    // Only self-contained rows may bypass the parser. Include incomplete
    // sequences, leading combining characters, long styles and split CRLF.
    const char *cases[] = {"\xcc\x81", "\x1b[1mred", "\t", "\x1b[1234m",
        "\x1b[38;2;21;31;45mOK\x1b[0m", "\x1b[2K", "a\177z", "é界😀",
        // The pen stays changed: another attribute, a color number that looks like a reset, no color.
        "\x1b[1;31mred\x1b[39m", "\x1b[38;5;39mX", "\x1b[48;2;1;2;49mX", "\x1b[38;5;0mX", "\x1b[11mX\x1b[22m",
        "\x1b[73mX\x1b[39;49m", "\x1b[4mX\x1b[21m", "\x1b[38;5mX\x1b[39m", "\x1b[38mX", "\x1b[0;7mX",
        "か\xe3\x82\x99"}; // This mark is two columns wide
    for (size_t i=0; i<sizeof cases/sizeof *cases; i++) {
        size_t len=0;
        for (int j=0; j<1026; j++) len+=sprintf(buf+len,"%s\r\n",j%55 ? "row" : cases[i]);
        terminalFeed(&t,buf,len-1);
        terminalFeed(&t,buf+len-1,1);
        vterm_input_write(original.vt,buf,len);
        sameScreen(&t,&original);
    }
    terminalFree(&original);
    terminalFree(&t);
    puts("Batched history matches normal parsing across scroll, modes and resize.");
}

// Test runners and boxes end a style with its own reset, and have more bytes than columns.
static void batchStyles(void) {
    static const char *styles[][2] = {{"1","22"},{"2","22"},{"3","23"},{"4","24"},{"21","24"},{"5","25"},{"7","27"},
        {"8","28"},{"9","29"},{"31","39"},{"97","39"},{"38;5;208","39"},{"38;2;1;2;3","39"},{"41","49"},{"107","49"},
        {"48;5;22","49"},{"1;32;44","39;22;49"},{"0;4","0"},{"1;91","00"}};
    static char buf[65536];
    for (size_t i=0; i<sizeof styles/sizeof *styles; i++) {
        for (int text=75; text<=78; text++) { // Up to the last column, over it by plain text, then by styled text
            Terminal original;
            terminalInit(&t,8,80);
            terminalInit(&original,8,80);
            size_t n = sprintf(buf,"\033[8H");
            for (int j=0; j<60; j++) {
                n += sprintf(buf+n,"│\033[%sm",styles[i][0]);
                for (int k=0; k<text; k++) n += sprintf(buf+n,"─");
                n += sprintf(buf+n,"界\033[%sm│\r\n",styles[i][1]);
            }
            terminalFeed(&t,buf,n);
            vterm_input_write(original.vt,buf,n);
            sameScreen(&t,&original);
#ifndef M4TERM_REFERENCE
            assert(!terminalHistoryLine(&t,-20)->encoded == (text==78));
#endif
            terminalFree(&original);
            terminalFree(&t);
        }
    }
}

// Each stream needs one rule of the scanner. Most of them leave the pen changed for the next line.
static void scannerRules(void) {
    static const struct { int cols, letters; const char *text; } streams[] = {
        {20,0,"\033[3mab\033[22mcd\r\nplain\r\n\033[m"}, {20,0,"\033[1mab\033[23mcd\r\nplain\r\n\033[m"},
        {20,0,"\033[41mab\033[39mcd\r\nplain\r\n\033[m"}, {20,0,"\033[31mab\033[49mcd\r\nplain\r\n\033[m"},
        {20,0,"\033[73mab\r\nplain\r\n\033[m"}, {20,0,"\033[38;5;1;4mab\033[39m\r\nplain\r\n\033[m"},
        // The same start twice, which wraps inside: at a letter and at a line
        {20,0,"abcdefghijklmnopqrstuvwxyéz\r\nabcdefghijklmnopqrstuvwxyéq\r\n"},
        {20,0,"────────────────────────x\r\n────────────────────────y\r\n"},
        {30,0,"ab〪〪〪〪〪〪〪cdefghijklmnopqrstuvwxyzabcdefghijklmnop\r\n"}, // These marks have a width
        {20,0,"aaaaaaaaaaaaaaaaaaaaaaaaa\033[31mbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\033[m\r\n"}, // Only its first row is plain
        {4,4400,"\r\n"}}; // More rows than the scanner has room for
    static char buf[8192];
    for (size_t i=0; i<sizeof streams/sizeof *streams; i++) {
        Terminal original;
        terminalInit(&t,5,streams[i].cols);
        terminalInit(&original,5,streams[i].cols);
        size_t n = sprintf(buf,"\033[5H");
        for (int j=0; j<8; j++) n += sprintf(buf+n,"begin%d\r\n",j);
        for (int j=0; j<streams[i].letters; j++) buf[n++] = 'a'+j%26;
        n += sprintf(buf+n,"%s",streams[i].text);
        while (n < 2300) n += sprintf(buf+n,"end%d\r\n",(int)(n%7));
        terminalFeed(&t,buf,n);
        vterm_input_write(original.vt,buf,n);
        sameScreen(&t,&original);
        terminalFree(&original);
        terminalFree(&t);
    }
}

// Ten and eleven styles do not fit into the space of 12 cells beside their text. The next row
// begins right behind it. Twice as many columns have room for them.
static void crowdedRows(void) {
    for (int styles=10; styles<=11; styles++) {
        Terminal roomy;
        terminalInit(&t,5,12);
        terminalInit(&roomy,5,24);
        char buf[600];
        size_t n = sprintf(buf,"\033[5H");
        for (int j=0; j<8; j++) n += sprintf(buf+n,"begin%d\r\n",j);
        for (int j=0; j<2; j++) {
            for (int i=0; i<styles; i++) n += sprintf(buf+n,"\033[%dm%c",31+i%6,'a'+i);
            n += sprintf(buf+n,"%s\033[m\r\n",styles==10 ? "é" : "");
        }
        for (int j=0; j<9; j++) n += sprintf(buf+n,"below%d\r\n",j);
        terminalFeed(&t,buf,n);
        terminalFeed(&roomy,buf,n);
        assert(t.history == 19 && roomy.history == 19);
        for (int row=-19; row<5; row++) for (int col=0; col<12; col++) {
            VTermScreenCell x = terminalCell(&t,row,col), y = terminalCell(&roomy,row,col);
            assert(x.chars[0] == y.chars[0] && vterm_color_is_equal(&x.fg,&y.fg));
        }
        terminalFree(&roomy);
        terminalFree(&t);
    }
}

static void emptyHistory(void) {
    terminalInit(&t, 3, 80);
    assert(sizeof t < sizeof(Line)*HistoryLimit);
    assert(!t.lines);
    t.limit=0;
    FEED("one\r\ntwo\r\nthree\r\n");
    assert(!t.lines && !t.history);
    t.limit=2;
    FEED("four\r\nfive\r\n");
    assert(t.history==2 && terminalCell(&t,-1,0).chars[0]=='t');
    terminalClear(&t);
    assert(!t.lines && !t.history);
    FEED("six\r\n");
    assert(t.history==1 && terminalCell(&t,-1,0).chars[0]=='f');
    terminalFree(&t);
}

static void compactHistory(void) {
    terminalInit(&t,2,104);
    t.limit=2;
    FEED("\033[1;38;2;12;34;56mAb\033[0m\tC\033[44m   \033[0m");
    VTermScreenCell cells[104];
    for (int c=0; c<104; c++) cells[c]=terminalCell(&t,0,c);
    FEED("\r\n界e\xcc\x81\r\n\033[8mhidden\033[0m\r\n");
    assert(terminalHistoryLine(&t,-2)->capacity < 512);
    for (int c=0; c<104; c++) {
        VTermScreenCell x=terminalCell(&t,-2,c);
        assert(x.width==cells[c].width && !memcmp(x.chars,cells[c].chars,sizeof x.chars));
        assert(!memcmp(&x.attrs,&cells[c].attrs,sizeof x.attrs));
        assert(vterm_color_is_equal(&x.fg,&cells[c].fg) && vterm_color_is_equal(&x.bg,&cells[c].bg));
    }
    assert(terminalHistoryLine(&t,-1)->widePacked);
    assert(terminalCell(&t,-1,0).width==2 && terminalCell(&t,-1,2).chars[1]==0x301);
    FEED("wrap\r\n");
    assert(terminalCell(&t,-1,0).attrs.conceal);
    FEED("end\r\n");
    assert(terminalCell(&t,-1,0).chars[0]=='w');
    terminalResize(&t,4,104);
    assert(terminalCell(&t,0,0).attrs.conceal && terminalCell(&t,1,0).chars[0]=='w');
    terminalFree(&t);
}

// A cursor observer can replace the parser after the text or after CR.
typedef struct { VTerm *vt; int remaining, controls; } CursorObserver;

static int collectControl(unsigned char c, void *user) {
    CursorObserver *o = user;
    o->controls = (o->controls<<8) | c;
    return 1;
}

static int changeParser(VTermPos pos, VTermPos old, int visible, void *user) {
    CursorObserver *o = user;
    static const VTermParserCallbacks sink = { .control=collectControl };
    if (!--o->remaining) vterm_parser_set_callbacks(o->vt,&sink,o);
    return 1;
}

static int observeTitle(int command, VTermStringFragment fragment, void *user) {
    int *calls=user;
    assert(command==2 && fragment.initial==(*calls==0) && fragment.final==(*calls==2));
    assert(fragment.len==(*calls==1 ? 0 : 1));
    (*calls)++;
    return 1;
}

static void emptyTitleFragment(void) {
    VTerm *vt=vterm_new(2,8);
    int calls=0;
    const VTermParserCallbacks cb={.osc=observeTitle};
    vterm_parser_set_callbacks(vt,&cb,&calls);
    vterm_input_write(vt,"\033]2;x",5);
    vterm_input_write(vt,"",0);
    assert(calls==2);
    vterm_input_write(vt,"y\007",2);
    assert(calls==3);
    vterm_free(vt);
}

static void lineEndCallbacks(void) {
    const VTermScreenCallbacks cb = { .movecursor=changeParser };
    for (int at=1; at<=2; at++) {
        terminalInit(&t,2,8);
        CursorObserver o = { .vt=t.vt, .remaining=at };
        vterm_screen_set_callbacks(t.screen,&cb,&o);
        FEED("ok\r\n");
        assert(o.controls==(at==1 ? 0x0d0a : 0x0a));
        terminalFree(&t);
    }
}

// Compare a compact row with one expanded between writes, including run and width limits.
static void compactEdits(void) {
    const int widths[] = {2,3,4,10,11,12,80,512,513};
    const char *const parts[] = {
        "A","\033[1mB","\033[3mC","\033[9mD","\033[4mE","\033[7mF","\033[31mG","\033[22mH","\033[24mI",
        "\033[0m\r\n","part","ial","\033[44m\033[K","\033[0m\r\n","x","\033[32my","\033[0m\r\n",
        "more","\033[2;2H","\033[0K","\033[1;1H\033[1\"qABC","\033[0\"qxyz","\033[1;1H\033[?2K",
        "\033[2;1Habc","\033[32md","\033[0m\rZ","\033[2@","\033[3;1He","\xcc\x81界",
        "\033[1;1H\033[2Kplain","\033#6","\033#5","\033[?1049hOther","\033[?1049l",
        "\033[4;1H\r\n","\033[31mred","\033[0m\r\n","trailing","\033[32m tail"
    };
    for (int i=0; i<sizeof widths/sizeof *widths; i++) {
        Terminal expanded;
        terminalInit(&t,4,widths[i]);
        terminalInit(&expanded,4,widths[i]);
        for (int j=0; j<sizeof parts/sizeof *parts; j++) {
            terminalFeed(&t,parts[j],strlen(parts[j]));
            terminalFeed(&expanded,parts[j],strlen(parts[j]));
            for (int r=0; r<4; r++) assert(vterm_screen_row(expanded.screen,r));
        }
        terminalResize(&t,6,17);
        terminalResize(&expanded,6,17);
        sameScreen(&t,&expanded);
        terminalFree(&expanded);
        terminalFree(&t);
    }
}

static void packedRuns(void) {
    terminalInit(&t,2,16);
    FEED("a\033[1;3;5;7;9;14;21;73mBC\033[0mdefghijklmno\033[7mP\r\n\r\n");
    assert(terminalHistoryLine(&t,-1)->packed);
    int cols;
    const void *row=terminalRow(&t,-1,&cols);
    assert(cols==16);
    VTermScreenCell cell={0};
    for (int i=0; i<cols; i++) {
        vterm_history_cell(row,i,cols,true,&cell);
        bool styled=i==1 || i==2;
        assert(cell.chars[0]=="aBCdefghijklmnoP"[i] && cell.width==1);
        assert(cell.attrs.reverse==(!styled && i!=15));
        assert(cell.attrs.bold==styled && cell.attrs.italic==styled && cell.attrs.blink==styled);
        assert(cell.attrs.strike==styled && cell.attrs.underline==(styled ? 2 : 0));
        assert(cell.attrs.font==(styled ? 4 : 0) && cell.attrs.small==styled);
        assert(cell.attrs.baseline==(styled ? VTERM_BASELINE_RAISE : VTERM_BASELINE_NORMAL));
    }
    terminalFree(&t);
}

static int oldPacked(int cols, const void *data, size_t size, bool reverse, void *user) {
    const unsigned char *bytes=data;
    assert(cols==12 && size>=cols+sizeof(uint32_t) && bytes[0]=='q');
    for (int i=1; i<cols; i++) assert(!bytes[i]);
    uint32_t end;
    memcpy(&end,bytes+cols,sizeof end);
    assert(end==cols);
    ++*(int *)user;
    return 0; // Ask for the same row expanded.
}

static int expandedRow(int cols, const void *data, size_t size, bool reverse, void *user) {
    assert(cols==12 && vterm_row_chars(data,0)[0]=='q' && !vterm_row_chars(data,11)[0]);
    *(int *)user += 2;
    return 1;
}

static int rejectPrefix(int cols, int used, const void *data, size_t size, bool reverse, void *user) {
    assert(cols==12 && used==10 && !memcmp(data,"qredredred",10));
    ++*(int *)user;
    return 0;
}

static int expandedPrefix(int cols, const void *data, size_t size, bool reverse, void *user) {
    VTermScreenCell first, red, blank;
    vterm_history_cell(data,0,cols,reverse,&first);
    vterm_history_cell(data,3,cols,reverse,&red);
    vterm_history_cell(data,11,cols,reverse,&blank);
    for (int i=0; i<10; i++) assert(vterm_row_chars(data,i)[0]=="qredredred"[i]);
    assert(!blank.chars[0]);
    assert(vterm_color_is_equal(&first.fg,&blank.fg) && !vterm_color_is_equal(&first.fg,&red.fg));
    *(int *)user += 2;
    return 1;
}

static void shortHistory(void) {
    int calls=0;
    terminalInit(&t,2,12);
    const VTermScreenCallbacks cb={.sb_pushpacked=oldPacked, .sb_pushrow=expandedRow};
    vterm_screen_set_callbacks(t.screen,&cb,&calls);
    FEED("q\r\n\r\n");
#ifdef M4TERM_REFERENCE
    assert(calls==2);
#else
    assert(calls==3);
#endif
    terminalFree(&t);

    // The original text must survive a declined compact row, even with overlap.
    calls=0;
    terminalInit(&t,2,12);
    const VTermScreenCallbacks prefix={.sb_pushpacked_prefix=rejectPrefix, .sb_pushrow=expandedPrefix};
    vterm_screen_set_callbacks(t.screen,&prefix,&calls);
    FEED("q\033[31mredredred\033[0m\r\n\r\n");
#ifdef M4TERM_REFERENCE
    assert(calls==2);
#else
    assert(calls==3);
#endif
    terminalFree(&t);

    terminalInit(&t,2,104);
    FEED("x\r\n\033[31mred\033[0m\r\n\r\n");
#ifndef M4TERM_REFERENCE
    Line *first=terminalHistoryLine(&t,-2), *second=terminalHistoryLine(&t,-1);
    assert(first->packed && first->capacity < 104);
    assert(second->packed && second->capacity < 104);
#endif
    assert(terminalCell(&t,-2,0).chars[0]=='x' && !terminalCell(&t,-2,1).chars[0]);
    VTermScreenCell red=terminalCell(&t,-1,2), blank=terminalCell(&t,-1,103);
    assert(red.chars[0]=='d' && !blank.chars[0] && !vterm_color_is_equal(&red.fg,&blank.fg));
    terminalResize(&t,4,104);
    assert(terminalCell(&t,0,0).chars[0]=='x' && terminalCell(&t,1,2).chars[0]=='d');
    terminalFree(&t);
}

// A batch can circle the ring before its last page fills. Alternate shared
// records and long rows, pop a partial page, then grow the history again.
static void mixedHistory(void) {
    Terminal direct;
    terminalInit(&t,3,640);
    terminalInit(&direct,3,640);
    t.limit=direct.limit=13;
    char data[16384];
    for (int phase=0; phase<3; phase++) {
        size_t size=0;
        for (int i=0; i<48; i++) {
            int width=(i+phase)%3 ? i%13+2 : 600;
            int n=snprintf(data+size,sizeof data-size,"%0*d\r\n",width,phase*48+i);
            assert(n>0 && (size_t)n<sizeof data-size);
            size+=n;
        }
        // Keep a scrolled viewport through more than one lap of the history ring.
        if (phase) t.offset=direct.offset=2;
        terminalFeed(&t,data,size);
        vterm_input_write(direct.vt,data,size);
        sameScreen(&t,&direct);
        assert(t.historyRevision == direct.historyRevision && t.head == direct.head);
        assert(t.offset == (phase ? t.limit : 0));
        terminalResize(&t,6+phase,640);
        terminalResize(&direct,6+phase,640);
        sameScreen(&t,&direct);
    }
    terminalFree(&t);
    terminalFree(&direct);
}

static void scrollReuse(void) {
    terminalInit(&t,2,80);
    t.limit=2;
    FEED("\033[31mred\033[0m\r\nblue\r\nmore\r\n");
    VTermScreenCell a=terminalCell(&t,-2,0);
    assert(a.chars[0]=='r' && terminalCell(&t,-1,0).chars[0]=='b');
    Line *last=t.decoded;
    VTermScreenCell again=terminalCell(&t,-2,0);
    assert(t.decoded==last && again.chars[0]=='r' && vterm_color_is_equal(&a.fg,&again.fg));
    FEED("after\r\n");
    assert(terminalCell(&t,-1,0).chars[0]=='m');
    terminalClear(&t);
    FEED("new\r\nfresh\r\n");
    assert(terminalCell(&t,-1,0).chars[0]=='n');
    terminalFree(&t);
}

static void tests(void) {
    char buf[333];
    // A control ends the ASCII run. Non-ASCII sends the whole span to the
    // decoder. The first byte is already known to be printable.
    terminalInit(&t, 2, 24);
    for (int len=7; len<=17; len++) for (int i=1; i<len; i++) for (int c=0; c<256; c++) {
        memset(buf+1,' ',len);
        buf[i+1] = c;
        int want = c >= 128 ? 0 : c < 32 || c == 127 ? i : len;
        assert(vterm_put_ascii(t.state,buf+1,len)==want);
    }
    terminalFree(&t);
    for (int c=0; c<256; c++) {
        for (int i=0; i<sizeof buf; i++) {
            memset(buf, ' ', sizeof buf);
            buf[i] = c;
            assert(ascii_run(buf,sizeof buf) == (c < 32 || c >= 127 ? i : sizeof buf));
            assert(ascii_run(buf,i) == i);
            for (int len=8; len<16 && i<len; len++)
                assert(ascii_run(buf,len) == (c < 32 || c >= 127 ? i : len));
        }
    }
    terminalInit(&t, 6, 16);
    FEED("\033]11;?");
    FEED("\033\\");
    size_t got = vterm_output_read(t.vt,buf,sizeof buf);
    const char response[] = "\033]11;rgb:1111/1515/1c1c\033\\";
    assert(got==sizeof(response)-1 && !memcmp(buf,response,got));
    FEED("0123456789abcdefxxx\r\n\033[38;2;12;34;56mhello world\033[0m");
    assert(terminalCell(&t,1,2).chars[0]=='x');
    assert(terminalRGB(&t,terminalCell(&t,2,10).fg)==0x0c2238);
    FEED("\r\n\xe7\x95");
    FEED("\x8c" "e\xcc\x81");
    assert(terminalCell(&t,3,0).width==2 && terminalCell(&t,3,2).chars[1]==0x301);
    FEED("\033[?1049hOTHER\033[?1049l");
    assert(!t.alternate && terminalCell(&t,0,1).chars[0]=='1');
    for (int i=0; i<5000; i++) {
        int n = snprintf(buf, sizeof buf, "\r\n%08d", i);
        terminalFeed(&t,buf,n);
    }
    assert(t.history==HistoryLimit && terminalCell(&t,-1,7).chars[0]=='3');
    terminalResize(&t,8,20);
    assert(terminalCell(&t,0,7).chars[0]=='2' && terminalCell(&t,7,7).chars[0]=='9');
    terminalResize(&t,4,12);
    assert(terminalCell(&t,3,7).chars[0]=='9');
    FEED("\033[3J");
    assert(!t.history);
    terminalFree(&t);
    terminalInit(&t,3,12);
    t.limit=2;
    FEED("abc\r\ndef\r\nxyz\r\n\033[1;32m1234567890\033[0m\r\nend\r\n!\r\n");
    assert(t.history==2 && terminalCell(&t,-1,0).attrs.bold);
    terminalClear(&t);
    t.limit=0;
    FEED("12345\r\n67890\r\n");
    assert(t.history==0);
    terminalFree(&t);
    puts("Scanner, wrapping, color, UTF-8, alternate screen, scrollback and resize passed.");
}

// Shrinking the window below a scroll region crashed on the next line of output.
static void shrinkBelowRegion(void) {
    const char *regions[] = {"\033[5;12r","\033[5r","\033[?69h\033[40;60s"};
    for (int i=0; i<3; i++) {
        terminalInit(&t,24,80);
        terminalFeed(&t,regions[i],strlen(regions[i]));
        terminalResize(&t,3,20);
        const char *text = "\033[H\n\n\n\nlast\033[2L\033[2M\033[S\033[T\033[2'}\033M";
        terminalFeed(&t,text,strlen(text));
        terminalFeed(&t,"\033[H\r\n\n\nend",9);
        assert(terminalCell(&t,2,0).chars[0]=='e');
        terminalFree(&t);
    }
}

// Restoring a cursor saved in a larger window wrote outside the screen.
static void restoreOutsideWindow(void) {
    terminalInit(&t,24,80);
    terminalFeed(&t,"\033[24;80H\0337",10);
    terminalResize(&t,3,20);
    terminalFeed(&t,"\0338x\r\nend",8);
    assert(terminalCell(&t,1,19).chars[0]=='x' && terminalCell(&t,2,0).chars[0]=='e');
    terminalFree(&t);
}

// U+0089 at the start of a line moved the cursor to column -1 and crashed on the next text.
static void encodedControls(void) {
    terminalInit(&t,3,20);
    terminalFeed(&t,"\xc2\x89",2);
    terminalFeed(&t,"ab\xc2",3);
    terminalFeed(&t,"\x9b" "c\xc2\x80\xc3\xa9",6);
    const uint32_t want[] = {'a','b','c',0xe9,0};
    for (int i=0; i<5; i++) assert(terminalCell(&t,0,i).chars[0]==want[i]);
    terminalFree(&t);
    for (int c=0x80; c<0xa0; c++) {
        const char control[] = { '\xc2', c, '\xc2', '\xa0', 'z' };
        terminalInit(&t,2,4);
        terminalFeed(&t,control,2);
        assert(!terminalCell(&t,0,0).chars[0]);
        // A no-break space in the same write stays.
        terminalFeed(&t,control,sizeof control);
        assert(terminalCell(&t,0,0).chars[0]==0xa0 && terminalCell(&t,0,1).chars[0]=='z');
        terminalFree(&t);
    }
}

// The second half of a character after plain text became U+FFFD.
static void splitCharacters(void) {
    const char *text = "ab\xc3\xa9z\xe6\x97\xa5\xe6\x9c\xac \xf0\x9f\x98\x80!";
    const uint32_t want[] = {'a','b',0xe9,'z',0x65e5,UINT32_MAX,0x672c,UINT32_MAX,' ',0x1f600,UINT32_MAX,'!',0};
    int size = strlen(text);
    for (int a=0; a<=size; a++) for (int b=a; b<=size; b++) {
        terminalInit(&t,3,20);
        if (a) terminalFeed(&t,text,a);
        if (b>a) terminalFeed(&t,text+a,b-a);
        if (b<size) terminalFeed(&t,text+b,size-b);
        for (int i=0; i<13; i++) assert(terminalCell(&t,0,i).chars[0]==want[i]);
        terminalFree(&t);
    }
}

// A character without width, or none at all, must not repeat for ever.
static void repeatWithoutWidth(void) {
    static const char *const cases[] = {"\33[b", "\342\200\213\33[b", "\314\201\33[9b"};
    alarm(20);
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        terminalInit(&t, 3, 10);
        terminalFeed(&t, cases[i], strlen(cases[i]));
        terminalFeed(&t, "x\33[2b", 5);
        VTermPos at;
        vterm_state_get_cursorpos(t.state, &at);
        assert(at.row == 0 && at.col == 3);
        terminalFree(&t);
    }
    alarm(0);
}

// Half of one column is still one column. At zero the cursor went to column -1.
static void doubleWidthInOneColumn(void) {
    terminalInit(&t, 2, 1);
    FEED("\33#6\33[D\33H\33[9C");
    VTermPos at;
    vterm_state_get_cursorpos(t.state, &at);
    assert(at.row >= 0 && at.row < 2 && at.col == 0);
    terminalFree(&t);
}

// Text with accents, wide and joined characters goes into the row as one run.
// The same bytes one at a time must give the same cells, cursor and wrap.
static void mixedRuns(void) {
    static const char *const cases[] = {
        "éabc\u0300defghijk\u036f",                                   // Marks on the fourth glyph.
        "αβγδ\u0483εζηθ界abc",                                        // Mark before a mixed-width suffix.
        "\u0370Ж\u0482Ω123456\033[2b",                                // Narrow limits, full row and repeat.
        "界abcdefghi\u0301jklmnop",                                   // Wrap with one column left.
        "caf\303\251 na\303\257ve \346\227\245\346\234\254 ok",         // One and two columns.
        "\303\2511234567\346\227\245x",                                 // Wide, one column left.
        "\303\25112345678\303\251y",                                    // Fills the row, then wraps.
        "\303\2511234567e\314\201z",                                    // Mark after the last-but-one cell.
        "\303\251\346\227\245\314\201a\342\200\215b",                   // Marks on wide and plain.
        "\33[?7l\303\25112345678\346\227\245\303\237!",                 // No wrap.
        "abcdef\33[1;2H\33[4h\303\251\346\227\245",                      // Insert mode.
        "\33#6\303\251\346\227\24512345",                              // Double-width row.
        "\33[31;1m\303\251\346\227\245\33[0m\303\237\33[3b",             // Pen, then repeat.
        "\303\251\346\227\245\303(\346\227",                          // Broken and cut bytes.
    };
    for (size_t i=0; i<sizeof cases/sizeof *cases; i++) {
        Terminal whole, bytes;
        terminalInit(&whole,4,10);
        terminalInit(&bytes,4,10);
        size_t length = strlen(cases[i]);
        terminalFeed(&whole,cases[i],length);
        for (size_t j=0; j<length; j++) terminalFeed(&bytes,cases[i]+j,1);
        sameScreen(&whole,&bytes);
        assert(whole.state->at_phantom == bytes.state->at_phantom);
        assert(whole.state->combine_width == bytes.state->combine_width);
        assert(!memcmp(&whole.state->combine_pos,&bytes.state->combine_pos,sizeof(VTermPos)));
        terminalFree(&whole);
        terminalFree(&bytes);
    }
    // Fixed cells, since both sides above share the code for one character.
    terminalInit(&t,2,4);
    FEED("\303\251\346\227\245\303\237x");
    assert(terminalCell(&t,0,0).chars[0] == 0xe9 && terminalCell(&t,0,0).width == 1);
    assert(terminalCell(&t,0,1).chars[0] == 0x65e5 && terminalCell(&t,0,1).width == 2);
    assert(terminalCell(&t,0,3).chars[0] == 0xdf);
    assert(terminalCell(&t,1,0).chars[0] == 'x' && t.state->lineinfo[1].continuation);
    terminalFree(&t);
    terminalInit(&t,2,10);
    FEED("abc\33[1;2H\33[4h\303\251"); // Insert mode moves the rest.
    assert(terminalCell(&t,0,0).chars[0] == 'a' && terminalCell(&t,0,1).chars[0] == 0xe9);
    assert(terminalCell(&t,0,2).chars[0] == 'b' && terminalCell(&t,0,3).chars[0] == 'c');
    terminalFree(&t);
}

// Inserting a wide character moved the rest by one column and overwrote a letter.
static void insertWide(void) {
    terminalInit(&t,2,6);
    FEED("abc\33[1;2H\33[4h\346\227\245");
    assert(terminalCell(&t,0,0).chars[0] == 'a' && terminalCell(&t,0,1).chars[0] == 0x65e5);
    assert(terminalCell(&t,0,1).width == 2);
    assert(terminalCell(&t,0,3).chars[0] == 'b' && terminalCell(&t,0,4).chars[0] == 'c');
    terminalFree(&t);
}

static unsigned seed;
static unsigned pick(unsigned n) { seed = seed*1664525u + 1013904223u; return (seed>>12) % n; }

// Random text, wide letters, marks, broken bytes, colors, cursor moves and modes.
// In one piece it takes the fast paths, in small pieces it cannot scan rows ahead.
static void randomStreams(void) {
    static const char *const parts[] = {
        "a", "word ", "1234567890", "\303\251", "\346\227\245", "\360\237\231\202", "e\314\201", "\342\200\215",
        "\357\270\217", "\303", "\346\227", "\377", "\302\240", "\33[31m", "\33[0m", "\33[1;44m", "\33[m",
        "\r\n", "\r\n", "\r\n", "\n", "\r", "\b", "\t", "\33[K", "\33[2J", "\33[H", "\33[5;3H", "\33[3b", "\33[2@", "\33[2P",
        "\33[?7l", "\33[?7h", "\33[4h", "\33[4l", "\33#6", "\33#5", "\33[2;5r", "\33[r", "\33[?1049h", "\33[?1049l", "\33(0", "\33(B",
        // Broken or rare UTF-8: too long, a surrogate, no character, too large, and the first and last of each length.
        "\300\257", "\340\200\257", "\355\240\200", "\357\277\276", "\360\200\200\257", "\364\220\200\200", "\370\210\200\200\200",
        "\302\200", "\337\277", "\340\240\200", "\357\277\275", "\360\220\200\200", "\364\217\277\277", "\320\226\321\217",
        // CSI with empty, huge, nested, broken off, interrupted or too many arguments.
        "\33[;3H", "\33[3;H", "\33[;;m", "\33[99999999999A", "\33[38;5;200m", "\33[>4;1m", "\33[??7l", "\33[?7;25$l", "\33[38:2::1:2:3m", "\33[4:3m", "\33[1\r;2H",
        "\33[3\33[2C", "\33[2\30", "\33[ q", "\33[1$", "\33[3;\177;1m", "\33[m\33[7m",
        "\33[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;31m", "\33[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;31m",
        "\33[1\"q", "\33[0\"q", "\33[?J", "\33M", "\33[L", "\33[2M", "\33[S", "\33[T", "\0337", "\0338",
    };
    static char stream[24576];
    for (unsigned round=0; round<60; round++) {
        seed = round;
        size_t length = 0;
        unsigned kinds = round%3 ? 24 : sizeof parts/sizeof *parts; // Mostly text, or everything.
        while (length+1024 < sizeof stream) {
            const char *part = parts[pick(kinds)];
            for (unsigned n=1+pick(6); n--; ) { size_t size=strlen(part); memcpy(stream+length,part,size); length+=size; }
        }
        Terminal whole, pieces;
        int rows = 1+pick(12), cols = 1+pick(40);
        terminalInit(&whole,rows,cols);
        terminalInit(&pieces,rows,cols);
        whole.limit = pieces.limit = 60;
        terminalFeed(&whole,stream,length);
        for (size_t at=0; at<length; ) {
            size_t n = pick(2) ? 1 : 1+pick(200);
            if (n > length-at) n = length-at;
            terminalFeed(&pieces,stream+at,n);
            at += n;
        }
        sameScreen(&whole,&pieces);
        assert(whole.state->at_phantom == pieces.state->at_phantom);
        terminalFree(&whole);
        terminalFree(&pieces);
    }
}

// Rows too long to skip make the scan pause. The first skipped row ends the pause,
// and neither may change what is on the screen.
static void scanPause(void) {
    static char longRows[40000], block[120000];
    size_t length = 0, used = 0;
    while (length+64 < sizeof longRows)
        length += snprintf(longRows+length,sizeof longRows-length,"\33[3%zum\303\251 row %zu goes past the edge\33[0m\r\n",length%8,length);
    Terminal whole, pieces;
    terminalInit(&whole,6,20);
    terminalInit(&pieces,6,20);
    terminalFeed(&whole,longRows,length);
    terminalFeed(&whole,longRows,length);
#ifdef M4TERM_REFERENCE
    assert(!whole.misses); // No scan or pause in the reference parser.
#else
    assert(whole.misses > 64);
#endif
    for (int i=0; i<2; i++) for (size_t at=0; at<length; at++) terminalFeed(&pieces,longRows+at,1);
    sameScreen(&whole,&pieces);
    while (used+16 < sizeof block) used += snprintf(block+used,sizeof block-used,"short %zu\r\n",used);
    terminalFeed(&whole,block,used);
    assert(!whole.misses);
    for (size_t at=0; at<used; at++) terminalFeed(&pieces,block+at,1);
    sameScreen(&whole,&pieces);
    terminalFree(&whole);
    terminalFree(&pieces);
}

static void feedText(Terminal *t, const char *text) { terminalFeed(t,text,strlen(text)); }

static void rowsAre(Terminal *t, const char *letters) {
    for (int row=0; letters[row]; row++) {
        uint32_t want = letters[row]=='.' ? 0 : letters[row];
        assert(terminalCell(t,row,0).chars[0]==want && terminalCell(t,row,t->cols-1).chars[0]==want);
    }
}

// Whole SGR sequences must produce the same pen as the byte parser, even
// across a pending wrap or when bold selects the bright foreground.
static void splitStyles(void) {
    for (int bright=0; bright<2; bright++) {
        Terminal whole, bytes;
        terminalInit(&whole,4,17);
        terminalInit(&bytes,4,17);
        vterm_state_set_bold_highbright(whole.state,bright);
        vterm_state_set_bold_highbright(bytes.state,bright);
#ifndef M4TERM_REFERENCE
        const long blue[]={1,34};
        assert(vterm_state_sgr(whole.state,blue,2));
        feedText(&bytes,"\033[1;34m");
        feedText(&whole,"\033[?6h");
        assert(!vterm_state_sgr(whole.state,blue,2));
        feedText(&whole,"\033[?6l");
#endif
        for (int n=0; n<16; n++) {
            char s[192];
            int fg=n<8 ? 30+n : 90+n-8;
            int len=snprintf(s,sizeof s,"\033[%dmA\033[1;%dmB\033[%dmC\033[%dmD\033[0mE\033[%dmF\033[mG",
                fg,fg,fg+10,fg,fg+10);
            terminalFeed(&whole,s,len);
            for (int i=0; i<len; i++) terminalFeed(&bytes,s+i,1);
        }
        sameScreen(&whole,&bytes);
        terminalFree(&whole);
        terminalFree(&bytes);
    }
}

// A reset clears every attribute and both colors, but not the protection of new cells.
static void resetPen(void) {
    Terminal t;
    terminalInit(&t,2,4);
    feedText(&t,"\33[1\"q\33[1;3;4;5;7;8;9;31;42;73;11mA\33[mB\33[2;1HC\33[?1J\33[?2J");
    const VTermScreenCell a = terminalCell(&t,0,0), b = terminalCell(&t,0,1), c = terminalCell(&t,1,0);
    assert(a.chars[0]=='A' && b.chars[0]=='B' && c.chars[0]=='C'); // Protected cells survive a selective erase.
    assert(a.attrs.bold && a.attrs.italic && a.attrs.underline && a.attrs.reverse && a.attrs.strike && a.attrs.font==1);
    assert(!b.attrs.bold && !b.attrs.italic && !b.attrs.underline && !b.attrs.blink && !b.attrs.reverse &&
        !b.attrs.conceal && !b.attrs.strike && !b.attrs.font && !b.attrs.small && !b.attrs.baseline);
    assert(VTERM_COLOR_IS_DEFAULT_FG(&b.fg) && VTERM_COLOR_IS_DEFAULT_BG(&b.bg) && !VTERM_COLOR_IS_DEFAULT_FG(&a.fg));
    terminalFree(&t);
}

static int checkArguments(const char *leader, const long args[], int count, const char *intermed, char command, void *user) {
    static const long expected[] = { CSI_ARG_MISSING, 0, 12, 123456, 31, CSI_ARG_MISSING };
    assert(leader && !strcmp(leader,"?") && !intermed && command=='l');
    assert(count == 6 && !memcmp(args,expected,sizeof expected));
    (*(int *)user)++;
    return 1;
}

// Compare the complete CSI with the byte parser at every split, including within a saturated number.
static void splitArguments(void) {
    const VTermParserCallbacks callbacks = { .csi = checkArguments };
    const char input[] = "\033[?;0;000000012;123456789;31;l";
    VTerm *vt = vterm_new(3,12);
    int calls = 0;
    vterm_parser_set_callbacks(vt,&callbacks,&calls);
    for (size_t i=0; i<sizeof input; i++) {
        calls = 0;
        vterm_input_write(vt,input,i);
        vterm_input_write(vt,input+i,sizeof input-1-i);
        assert(calls == 1);
    }
    vterm_free(vt);
}

// An empty argument is not 0: only a 0 picks the first color of the palette.
static void emptyArgument(void) {
    Terminal t;
    terminalInit(&t,1,4);
    feedText(&t,"\33[38;5;mA\33[38;5;0mB\33[38;5;;1mC");
    const VTermScreenCell a = terminalCell(&t,0,0), b = terminalCell(&t,0,1), c = terminalCell(&t,0,2);
    assert(VTERM_COLOR_IS_DEFAULT_FG(&a.fg) && VTERM_COLOR_IS_INDEXED(&b.fg) && !b.fg.indexed.idx && c.attrs.bold);
    feedText(&t,"\r\33[@x"); // Without an argument it inserts one column. @ is no private marker.
    assert(terminalCell(&t,0,0).chars[0] == 'x' && terminalCell(&t,0,1).chars[0] == 'A');
    terminalFree(&t);
}

// Scrolls over the full width move row numbers, not cells.
static void rowsMove(void) {
    static const struct { const char *steps, *rows; } cases[] = {
        {"\33[2;5r\33[2;1H\33M", "a.bcdf"},              // Reverse line feed in a region.
        {"\33[2;5r\33[2;1H\33M\33M\33M", "a...bf"},
        {"\33[2;5r\33[2;1H\33[9L", "a....f"},            // More than the region has.
        {"\33[3;1H\33[2L", "ab..cd"},                    // Insert and delete lines.
        {"\33[3;1H\33[2M", "abef.."},
        {"\33[2;4r\33[S", "acd.ef"},                     // Scroll up and down.
        {"\33[2;4r\33[T", "a.bcef"},
        {"\33[2;5r\33[2;1H\33M\33[r\33[S", ".bcdf."},    // One table for regions and the whole screen.
        {"\33[?1049h\33[HAA\33[1;1H\33[L\33[?1049l", "abcdef"}, // Each screen has its own.
        {"\r\ngg", "bcdefg"},                            // Resize with a shifted row window.
        {"\r\ngg\33[3;1H\33[2L", "bc..de"},
        {"\r\ngg\33[?1049h\33[6;1Hyy\r\nzz\33[?1049l", "bcdefg"},
    };
    for (size_t i=0; i<sizeof cases/sizeof *cases; i++) {
        Terminal t;
        terminalInit(&t,6,2);
        feedText(&t,"aa\r\nbb\r\ncc\r\ndd\r\nee\r\nff");
        feedText(&t,cases[i].steps);
        rowsAre(&t,cases[i].rows);
        // A resize reads the rows in screen order.
        terminalResize(&t,6,5);
        for (int row=0; row<6; row++)
            assert(terminalCell(&t,row,0).chars[0] == (cases[i].rows[row]=='.' ? 0 : cases[i].rows[row]));
        terminalFree(&t);
    }
    // The cells stay where they are, also in a region.
    {
        Terminal t;
        terminalInit(&t,6,2);
        const void *second = vterm_screen_row(t.screen,1);
        feedText(&t,"\33[2;5r\33[2;1H\33M");
#ifdef M4TERM_REFERENCE
        assert(vterm_screen_row(t.screen,1) == second); // The reference copies the cells.
#else
        assert(vterm_screen_row(t.screen,2) == second);
#endif
        terminalFree(&t);
    }
    // With side margins only a part of each row moves.
    Terminal t;
    terminalInit(&t,3,3);
    feedText(&t,"abc\r\ndef\r\nghi\33[?69h\33[2;3s\33[1;2H\33[L");
    assert(terminalCell(&t,1,0).chars[0]=='d' && terminalCell(&t,1,1).chars[0]=='b' && terminalCell(&t,2,2).chars[0]=='f');
    terminalFree(&t);
}

// An accent, or the second half of an emoji, that arrives in the next read.
static void accentInNextRead(void) {
    static const struct { const char *first, *second; int row, col; uint32_t base, mark; } cases[] = {
        {"abce", "\314\201", 0, 3, 'e', 0x301},                      // Right edge.
        {"abe", "\314\201", 0, 2, 'e', 0x301},                       // Before the edge.
        {"ab\346\227\245", "\314\201", 0, 2, 0x65e5, 0x301},         // Wide letter at the edge.
        {"\33[?7labce", "\314\201", 0, 3, 'e', 0x301},               // Without line wrap.
        {"\33#6ae", "\314\201", 0, 1, 'e', 0x301},                   // Double-width line.
        {"abcde", "\314\201", 1, 0, 'e', 0x301},                     // First letter after the wrap.
        {"abc\342\230\200", "\357\270\217", 0, 3, 0x2600, 0xfe0f},   // Emoji form of a sign.
    };
    for (size_t i=0; i<sizeof cases/sizeof *cases; i++) {
        Terminal t;
        terminalInit(&t,3,4);
        feedText(&t,cases[i].first);
        feedText(&t,cases[i].second);
        VTermScreenCell cell = terminalCell(&t,cases[i].row,cases[i].col);
        assert(cell.chars[0] == cases[i].base && cell.chars[1] == cases[i].mark && !cell.chars[2]);
        terminalFree(&t);
    }
    // A cursor that has moved away takes no accent along.
    Terminal t;
    terminalInit(&t,3,4);
    feedText(&t,"abce\r");
    feedText(&t,"\314\201");
    assert(terminalCell(&t,0,3).chars[0] == 'e' && !terminalCell(&t,0,3).chars[1]);
    terminalFree(&t);
}

// "tput sgr0" selects US-ASCII. Text after it must still take the fast paths.
static void plainSetStaysFast(void) {
    Terminal t;
    terminalInit(&t,4,20);
    feedText(&t,"\33(B\33[m");
    assert(vterm_utf8_ready(&t.state->encoding[0]));
    static char rows[8192];
    size_t length = 0;
    while (length+16 < sizeof rows) length += snprintf(rows+length,sizeof rows-length,"row %zu\r\n",length);
    feedText(&t,"\n\n\n\r");
    terminalFeed(&t,rows,length);
    assert(t.history);
#ifdef M4TERM_REFERENCE
    assert(!terminalHistoryLine(&t,-t.history/2)->encoded);
#else
    assert(terminalHistoryLine(&t,-t.history/2)->encoded); // Rows went to history as one batch.
#endif
    // Line drawing still switches on and off, in any order with UTF-8 letters.
    feedText(&t,"\33[H\33[2J\33(0q\303\251q\33(Bq\303\251\33)B\33)0\16x\17x");
    static const uint32_t want[] = {0x2500,0xe9,0x2500,'q',0xe9,0x2502,'x'};
    for (int i=0; i<7; i++) assert(terminalCell(&t,0,i).chars[0] == want[i]);
    // Half a letter before the switch does not swallow the text after it.
    feedText(&t,"\33[2;1H\303\33(Bok");
    assert(terminalCell(&t,1,0).chars[0] == 0xfffd && terminalCell(&t,1,1).chars[0] == 'o');
    terminalFree(&t);
}

static void erasedTail(void) {
    terminalInit(&t, 3, 20);
    FEED("\033[41m\033[2K\033[15Gxy\033[2K");
    assert(!terminalCell(&t, 0, 14).chars[0]);
    VTermScreenCell red = terminalCell(&t, 0, 19);
    FEED("\033[44m\033[2K");
    VTermScreenCell blue = terminalCell(&t, 0, 19);
    assert(!vterm_color_is_equal(&red.bg, &blue.bg));
    FEED("\033[1;18H\033[1\"qZ\033[0\"q\033[?2K");
    assert(terminalCell(&t, 0, 17).chars[0] == 'Z');
    assert(vterm_screen_blank_start(t.screen,0) == t.cols);
    FEED("\033[2K");
    assert(!terminalCell(&t, 0, 17).chars[0]);
    assert(vterm_screen_blank_start(t.screen,0) == 0);
    terminalFree(&t);
}

// The hidden half of a wide character keeps an old pen that nothing reads.
static void sameText(Terminal *a, Terminal *b) {
    VTermPos p, q;
    vterm_state_get_cursorpos(a->state,&p);
    vterm_state_get_cursorpos(b->state,&q);
    assert(p.row==q.row && p.col==q.col && a->history==b->history);
    for (int row=-a->history; row<a->rows; row++) for (int col=0; col<a->cols; col++) {
        VTermScreenCell x=terminalCell(a,row,col), y=terminalCell(b,row,col);
        assert(x.chars[0]==y.chars[0]);
        if (x.chars[0]==UINT32_MAX) continue;
        for (int i=0; i<VTERM_MAX_CHARS_PER_CELL && x.chars[i]; i++) assert(x.chars[i]==y.chars[i]);
        assert(x.width==y.width && !memcmp(&x.attrs,&y.attrs,sizeof x.attrs));
        assert(vterm_color_is_equal(&x.fg,&y.fg) && vterm_color_is_equal(&x.bg,&y.bg));
    }
}

// Rows of every width up to 256: in one piece, byte by byte, and with all rows expanded to cells after
// each part. Tabs and moves leave gaps, pens change anywhere, and the last rows go to the history.
static void sameOnEveryPath(void) {
    static const char *const parts[] = {
        "a", "word ", "\t", "\t\t", "\033[5C", "\033[31m", "\033[0m", "\033[48;5;17m", "\033[K", "0123456789abcdef",
        "\303\251", "\347\225\214", "\360\237\230\200", "\342\234\205", "e\314\201", "\033[4m", "\033[12G", "x\r\ty"
    };
    enum { Rows = 4 };
    seed = 77;
    for (int cols=3; cols<=256; cols++) {
        Terminal whole, bytes, cells;
        terminalInit(&whole,Rows,cols);
        terminalInit(&bytes,Rows,cols);
        terminalInit(&cells,Rows,cols);
        char text[8192];
        size_t n = 0, ends[2000];
        int count = 0;
        for (int row=0; row<3*Rows; row++) {
            for (size_t start=n; n-start < cols; ends[count++]=n) {
                // Every third row holds only text and tabs.
                const char *part = parts[pick(row%3 ? sizeof parts/sizeof *parts : 4)];
                n += strlen(strcpy(text+n,part));
            }
            n += strlen(strcpy(text+n,row%4 ? "\r\n" : "\n"));
            ends[count++] = n;
        }
        assert(n < sizeof text && count < 2000);
        terminalFeed(&whole,text,n);
        for (size_t i=0; i<n; i++) terminalFeed(&bytes,text+i,1);
        for (size_t i=0, at=0; i<count; at=ends[i++]) {
            terminalFeed(&cells,text+at,ends[i]-at);
            for (int row=0; row<Rows; row++) terminalCell(&cells,row,0);
        }
        sameText(&whole,&bytes);
        sameText(&whole,&cells);
        terminalFree(&whole);
        terminalFree(&bytes);
        terminalFree(&cells);
    }
}

// Inserted or deleted cells, the other screen and a new size forget where the text of each row ends.
// A tab that comes after them, and the way to the history, must leave that text alone.
static void gapOnUnknownRow(void) {
    static const char *const forget[] = { "\033[@", "\033[P", "\033[?1049h\033[?1049l", "" };
    for (size_t i=0; i<sizeof forget/sizeof *forget; i++) {
        Terminal t;
        terminalInit(&t,3,24);
        feedText(&t,"\033[2;1Habcdefghijklmnop\033[1;1H");
        feedText(&t,forget[i]);
        if (!*forget[i]) terminalResize(&t,3,30);
        feedText(&t,"\033[2;1H\tX\tY");
        for (int c=0; c<16; c++) assert(terminalCell(&t,1,c).chars[0] == (c==8 ? 'X' : 'a'+c));
        assert(terminalCell(&t,1,16).chars[0]=='Y' && !terminalCell(&t,1,17).chars[0]);
        terminalFree(&t);

        // The same for a row with a wide character that leaves the screen.
        terminalInit(&t,3,24);
        feedText(&t,"\033[2;1H\347\225\214cdefghijklmnop\033[1;1H");
        feedText(&t,forget[i]);
        if (!*forget[i]) terminalResize(&t,3,30);
        feedText(&t,"\033[3;1H\r\n\n");
        assert(t.history==2 && terminalCell(&t,-1,0).chars[0]==0x754c && terminalCell(&t,-1,0).width==2);
        for (int c=2; c<16; c++) assert(terminalCell(&t,-1,c).chars[0] == 'a'+c);
        assert(!terminalCell(&t,-1,16).chars[0]);
        terminalFree(&t);
    }
}

// More colors than a compact row keeps: text and colors survive in the row and in history.
static void manyPens(void) {
    for (int count=60; count<=150; count+=90) for (int saved=0; saved<2; saved++) {
        Terminal t;
        terminalInit(&t,2,200);
        for (int i=0; i<count; i++) {
            char pen[16];
            sprintf(pen,"\033[%dm%c",31+i%6,'a'+i%26);
            feedText(&t,pen);
        }
        if (saved) feedText(&t,"\033[0m\r\n\r\n");
        for (int i=0; i<count; i++) {
            VTermScreenCell cell = terminalCell(&t,-saved,i), same = terminalCell(&t,-saved,i%6), next = terminalCell(&t,-saved,i+1);
            assert(cell.chars[0] == 'a'+i%26 && terminalRGB(&t,cell.fg) == terminalRGB(&t,same.fg));
            assert(terminalRGB(&t,cell.fg) != terminalRGB(&t,next.fg));
        }
        terminalFree(&t);
    }
}

// Erased accents leave their second code point behind. The saved row must still end in one empty run.
static void savedEnd(void) {
    Terminal t;
    terminalInit(&t,2,60);
    for (int i=0; i<20; i++) feedText(&t,"e\314\201x");
    feedText(&t,"\r\033[44m\033[K\347\225\214\033[0m\r\n\r\n");
#ifndef M4TERM_REFERENCE
    assert(terminalHistoryLine(&t,-1)->widePacked);
#endif
    const VTermScreenCell wide = terminalCell(&t,-1,0), first = terminalCell(&t,-1,2), last = terminalCell(&t,-1,59);
    assert(wide.chars[0]==0x754c && wide.width==2 && !first.chars[0] && !last.chars[0]);
    assert(VTERM_COLOR_IS_INDEXED(&first.bg) && vterm_color_is_equal(&first.bg,&last.bg) && vterm_color_is_equal(&first.bg,&wide.bg));
    terminalFree(&t);
}

// A short prefix with combining marks fits in history even in a wide window.
// Its erased suffix keeps its own background across a resize.
static void savedMarks(void) {
    Terminal t;
    terminalInit(&t,2,256);
    feedText(&t,"a\314\201e\314\201\033[44m\033[K\033[0m\r\n\r\n");
#ifndef M4TERM_REFERENCE
    Line *line = terminalHistoryLine(&t,-1);
    assert(line && line->widePacked==4 && line->packedCols==2);
#endif
    for (int row=-1; row<=0; row++) {
        if (!row) terminalResize(&t,3,256);
        VTermScreenCell a = terminalCell(&t,row,0), e = terminalCell(&t,row,1), last = terminalCell(&t,row,255);
        assert(a.chars[0]=='a' && a.chars[1]==0x301 && e.chars[0]=='e' && e.chars[1]==0x301);
        assert(!last.chars[0] && VTERM_COLOR_IS_INDEXED(&last.bg) && last.bg.indexed.idx==4);
    }
    terminalFree(&t);
}

// The second half of a wide character has the pen of the first. It used to keep what stood
// there before, so a copy had a space behind a letter written over hidden text.
static void secondHalf(void) {
    static const char *const letters[] = {"\346\227\245","\346\227\245\314\201"}; // The second one takes the general path.
    for (int i=0; i<2; i++) {
        terminalInit(&t,2,20);
        FEED("\033[8;41mhidden\033[0;1;32m\r");
        feedText(&t,letters[i]);
        VTermScreenCell first = terminalCell(&t,0,0), second = terminalCell(&t,0,1);
        assert(first.width == 2 && second.chars[0] == UINT32_MAX);
        assert(first.attrs.bold && !memcmp(&first.attrs,&second.attrs,sizeof first.attrs));
        assert(vterm_color_is_equal(&first.fg,&second.fg) && vterm_color_is_equal(&first.bg,&second.bg));
        // Protected text stays in a selective erase, as a whole.
        FEED("\033[2J\033[1;1H\033[1\"q");
        feedText(&t,letters[i]);
        FEED("\033[0\"qx\033[?1K");
        assert(terminalCell(&t,0,0).width == 2 && !terminalCell(&t,0,2).chars[0]);
        terminalFree(&t);
    }
}

// Rows with more than ASCII stay compact too. Reading a cell expands its row, so a terminal
// that is read after each piece shows what the cells alone would hold.
static void wideRows(void) {
    static const char *const parts[] = {"✓","│ ","界","日本語","😀","é","ok","plain text ","0123456789ABCDEF","\033[32m","\033[1;44m",
        "\033[0m","\033[39;49m","\t","\033[5C","\033[7G","\033[2G","\033[K","\033[1K","\033[2K","\r","\r\n","\r\n","\n","\033[A",
        "\033[3X","\033[2P","\033[@","\314\201","\033[8mx\033[28m","\033[3b","\033[41m\r\n\033[0m"};
    for (int cols=1; cols<=70; cols++) {
        Terminal a, b;
        terminalInit(&a,5,cols);
        terminalInit(&b,5,cols);
        seed = cols;
        for (int i=0; i<500; i++) {
            const char *part = parts[pick(sizeof parts/sizeof *parts)];
            feedText(&a,part);
            feedText(&b,part);
            for (int row=0; row<5; row++) terminalCell(&b,row,0);
        }
        sameScreen(&a,&b);
        terminalFree(&a);
        terminalFree(&b);
    }
    Terminal t;
    terminalInit(&t,2,80);
    feedText(&t,"\033[32m✓\033[0m 界\r\nred \033[31mred\033[0m ─\r\n😀\r\n\r\n");
#ifndef M4TERM_REFERENCE
    // Two bytes for each of the four or nine columns in use, or four bytes. Then the pens.
    const Line *check = terminalHistoryLine(&t,-3), *box = check+1, *face = check+2;
    assert(check->widePacked==2 && check->capacity==4*2+2*36);
    assert(box->widePacked==2 && box->capacity==9*2+3*36);
    assert(face->widePacked==4 && face->capacity==2*4+36);
#endif
    assert(terminalCell(&t,-3,0).chars[0]==0x2713 && terminalCell(&t,-3,2).width==2 && terminalCell(&t,-3,3).chars[0]==UINT32_MAX);
    assert(terminalCell(&t,-2,6).chars[0]=='d' && terminalCell(&t,-2,8).chars[0]==0x2500 && terminalCell(&t,-1,0).chars[0]==0x1f600);
    // The next row in the same place holds ASCII and needs one byte for each column again.
    feedText(&t,"─\r\n\r\033[2Kplain\r\n\r\n");
#ifndef M4TERM_REFERENCE
    assert(terminalHistoryLine(&t,-2)->packed || terminalHistoryLine(&t,-1)->packed);
#endif
    // The renderer may not take a compact row with an accent for ASCII.
    int used;
    VTermScreenCell style;
    feedText(&t,"\033[2J\033[Hcafé");
    assert(!terminalAsciiRow(&t,0,&used,&style));
    terminalFree(&t);
}

// Remembered widths of the first plane and the emoji block must not share a place.
static void rememberedWidths(void) {
    // A cached standalone width of zero can mean a control, a normal mark
    // or a mark that also occupies two cells when appended to a cluster.
    static const struct { uint32_t cp; int width, mark, columns; } cases[] = {
        {0,0,0,0}, {0x1f,-1,0,0}, {0x7f,-1,0,0}, {0x9f,-1,0,0}, {0xa0,1,0,1},
        {0x300,0,1,0}, {0x1100,2,0,2}, {0x302a,2,1,0}, {0x309a,2,1,0},
        {0x10a01,0,1,0}, {0x1fa01,1,0,1}, {0x1f600,2,0,2}, {0x20000,2,0,2}
    };
    for (int round=0; round<2; round++) for (size_t i=0; i<sizeof cases/sizeof *cases; i++) {
        assert(vterm_unicode_columns(cases[i].cp)==cases[i].columns);
        assert(vterm_unicode_width(cases[i].cp)==cases[i].width);
        assert(vterm_unicode_is_combining(cases[i].cp)==cases[i].mark);
    }
    for (int round=0; round<2; round++) for (uint32_t c=0x20; c<0x21000; c++) {
        int columns = vterm_unicode_is_combining(c) ? 0 : vterm_unicode_width(c);
        assert(vterm_unicode_columns(c) == (columns < 0 ? 0 : columns));
    }
}

int main(int argc, char **argv) {
    sameOnEveryPath();
    rememberedWidths();
    wideRows();
    gapOnUnknownRow();
    savedEnd();
    savedMarks();
    manyPens();
    erasedTail();
    splitArguments();
    splitStyles();
    emptyArgument();
    resetPen();
    rowsMove();
    accentInNextRead();
    plainSetStaysFast();
    randomStreams();
    scanPause();
    insertWide();
    secondHalf();
    mixedRuns();
    doubleWidthInOneColumn();
    repeatWithoutWidth();
    emptyHistory();
    shrinkBelowRegion();
    restoreOutsideWindow();
    encodedControls();
    batchStyles();
    scannerRules();
    crowdedRows();
    splitCharacters();
    compactHistory();
    emptyTitleFragment();
    lineEndCallbacks();
    compactEdits();
    packedRuns();
    shortHistory();
    mixedHistory();
    scrollReuse();
    tests();
    prefixTest();
    regionBatch();
    wrappedRun();
    wrappedHistory();
    batchTests();
    if (argc == 2 && !strcmp(argv[1],"--check")) return 0;
    terminalInit(&t, 38, 120);
    char block[80 * 256];
    memset(block,'a',sizeof block);
    for (int i=0; i<256; i++) memcpy(block+80*i+78,"\r\n",2);
    for (int i=0; i<32; i++) terminalFeed(&t,block,sizeof block);
    for (int r=0; r<5; r++) {
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int i=0; i<512; i++) terminalFeed(&t,block,sizeof block);
        double seconds = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start)*1e-9;
        printf("10 MiB text, 120x38 with scrollback: %.1f MiB/s\n",10.0/seconds);
    }
    terminalFree(&t);
}
