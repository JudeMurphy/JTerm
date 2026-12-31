#include "../Terminal.h"
#include <assert.h>
#include <string.h>
#include <stdio.h>

int main(void) {
    Terminal t;
    static const char *lines[] = {
        "A\033[31mred\033[0m 你好 🌀 \r\n", "a\xcc\x81", "\033[2K\r",
        "a very long line to exercise wrapping, resize, screen rotation and scrollback ",
        "\033[?1049h\033[Halt\033[?1049l", "\r\n", "\033[2J\033[H", "\033[?25l\033[?25h",
        "id\tname\t\033[33mvalue\033[0m\t9", "\033[41m\033[K\033[0m\033[5C#", "\tab\033[3@\tc",
    };
    for (int i=0; i<100; i++) {
        terminalInit(&t,24,80);
        t.limit=32;
        char burst[8192];
        size_t length=0;
        while (length+64<sizeof burst)
            length+=snprintf(burst+length,sizeof burst-length,"日本語 \033[33m%zu\033[0m e\xcc\x81\r\n",length);
        terminalFeed(&t,burst,length);
        terminalFeed(&t,burst,length-i);
        assert(t.history==32);
        for (int row=-32; row<0; row++) (void)terminalCell(&t,row,0);
        terminalFeed(&t,burst+length-i,i);
        burst[i*41]=(char)(0x80+i);
        terminalFeed(&t,burst,length);
        for (int j=0; j<1000; j++) {
            const char *s = lines[(j*7+i*j/12)%11];
            for (size_t n=0; n<strlen(s); n++) terminalFeed(&t,s+n,1);
            if (j%13==0) terminalResize(&t,3+(j+i)%40,10+(j*11+i)%128);
            VTermPos p;
            vterm_state_get_cursorpos(t.state,&p);
            assert(p.row>=0 && p.row<t.rows && p.col>=0 && p.col<t.cols);
            assert(t.history<=32);
            if (t.history) (void)terminalCell(&t,-t.history,0);
        }
        terminalClear(&t);
        terminalFree(&t);
    }
    // More rows than the screen keeps track of.
    terminalInit(&t,140,20);
    for (int i=0; i<500; i++) {
        char row[32];
        terminalFeed(&t,row,snprintf(row,sizeof row,"界\t%03d\033[K\r\n",i));
    }
    for (int row=-t.history; row<t.rows-1; row++)
        assert(terminalCell(&t,row,0).chars[0]==0x754c && terminalCell(&t,row,10).chars[0]=='0'+(row+t.history)%10);
    terminalFree(&t);
    puts("100 terminal lifecycles and 100,000 fragmented writes passed");
}
