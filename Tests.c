#include "Terminal.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

extern size_t ascii_run(const char *, size_t);
#define FEED(s) terminalFeed(&t, s, sizeof(s)-1)
static Terminal t;

static void tests(void) {
    char buf[100];
    for (int c=0; c<256; c++) {
        for (int i=0; i<96; i++) {
            memset(buf, ' ', sizeof buf);
            buf[i] = c;
            assert(ascii_run(buf,96) == (c < 32 || c >= 127 ? i : 96));
            assert(ascii_run(buf,i) == i);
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

int main(void) {
    tests();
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
