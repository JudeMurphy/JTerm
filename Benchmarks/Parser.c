// Parser-only counterpart to Throughput.c. No PTY, rendering or reply timing.
#include "Terminal.h"
#include <stdio.h>
#include <string.h>
#include <time.h>

int main(void) {
    static const char *prefix[] = {
        "", "\033[1;32mPASS\033[0m \033[34mfile.c\033[0m ", "café 日本語 Δοκιμή → "
    };
    static Terminal t;
    char block[256*64];
    double total = 0;
    for (int k=0; k<3; k++) {
        size_t n = strlen(prefix[k]);
        if (n > 62) return 1;
        for (int row=0; row<256; row++) {
            char *p = block+64*row;
            memcpy(p,prefix[k],n);
            memset(p+n,'A'+row%26,62-n);
            memcpy(p+62,"\r\n",2);
        }
        terminalInit(&t,29,104);
        for (int i=0; i<32; i++) terminalFeed(&t,block,sizeof block);
        int blocks = 7*(128>>k);
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int i=0; i<10*blocks; i++) terminalFeed(&t,block,sizeof block);
        double ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start)*1e-6/10;
        total += ms;
        printf("%g MiB in %.3f ms\n",blocks/64.0,ms);
        terminalFree(&t);
    }
    printf("24.5 MiB parser total %.3f ms\n",total);
}
