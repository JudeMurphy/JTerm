// Run in a fresh interactive session. Measures from first write to cursor report.
#include <errno.h>
#include <signal.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <sys/sysctl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static struct termios saved;
static void restore(void) { tcsetattr(STDIN_FILENO,TCSANOW,&saved); }
static void stop(int sig) { restore(); _exit(128+sig); }
static void sendAll(const char *p, size_t len) {
    while (len) {
        ssize_t n = write(STDOUT_FILENO,p,len);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { perror("write"); exit(1); }
        p += n;
        len -= n;
    }
}
static void syncCursor(void) {
    sendAll("\033[6n",4);
    char response[64] = {0};
    for (size_t i=0; i<sizeof(response)-1; i++) {
        if (read(STDIN_FILENO,response+i,1) != 1) break;
        if (response[i]=='R') {
            int row,col;
            if (sscanf(response,"\033[%d;%dR",&row,&col)==2) return;
            break;
        }
    }
    fprintf(stderr,"No cursor report received.\r\n");
    exit(1);
}
static int compareTime(const void *x, const void *y) {
    uint64_t a = *(const uint64_t *)x, b = *(const uint64_t *)y;
    return (a>b)-(a<b);
}

// Walk past the shell and login so CPU and memory belong to the terminal.
static pid_t host(void) {
    for (pid_t pid=getppid(); pid>1;) {
        struct kinfo_proc info;
        size_t len=sizeof info;
        int mib[]={CTL_KERN,KERN_PROC,KERN_PROC_PID,pid};
        if (sysctl(mib,4,&info,&len,NULL,0) || len!=sizeof info) break;
        const char *name=info.kp_proc.p_comm;
        if (!strcmp(name,"JTerm") || !strcmp(name,"Terminal") ||
            !strcmp(name,"rio") || !strcmp(name,"kitty") || !strcmp(name,"ghostty")) return pid;
        pid=info.kp_eproc.e_ppid;
    }
    return -1;
}

static FILE *report;
static pid_t pid;
static struct winsize size;
static double msPerTick;
static const double MiB=1024*1024;

static void sample(const char *stage, int run, size_t bytes, double ms) {
    struct rusage_info_v4 r;
    struct winsize current;
    if (ioctl(1,TIOCGWINSZ,&current) || current.ws_col!=size.ws_col || current.ws_row!=size.ws_row) {
        fprintf(stderr,"Grid changed during benchmark.\r\n");
        exit(1);
    }
    fprintf(report,"%d,%d,%s,%d,%zu,%.6f,",size.ws_col,size.ws_row,stage,run,bytes,ms);
    if (pid>0 && !proc_pid_rusage(pid,RUSAGE_INFO_V4,(rusage_info_t *)&r))
        fprintf(report,"%.6f,%llu,%llu,%llu\n",(r.ri_user_time+r.ri_system_time)*msPerTick,
                r.ri_phys_footprint,r.ri_resident_size,r.ri_lifetime_max_phys_footprint);
    else fputs(",,,\n",report);
    if (fflush(report)) { perror("report"); exit(1); }
}

typedef struct { double ms, rate; } Timing;

static Timing burst(const char *name, const char *prefix, int blocks, uint64_t *totalNs) {
    uint64_t trials[8];
    char block[64*256];
    size_t n=strlen(prefix);
    if (n>62) abort();
    for (int i=0;i<256;i++) {
        char *line=block+i*64;
        memcpy(line,prefix,n);
        memset(line+n,'A'+i%26,62-n);
        memcpy(line+62,"\r\n",2);
    }
    for (int r=0;r<=7;r++) {
        uint64_t start=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int i=0;i<blocks;i++) sendAll(block,sizeof block);
        syncCursor();
        trials[r]=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
        // Keep the final draw out of the next trial's CPU measurement.
        usleep(100000);
        sample(name,r,blocks*sizeof block,trials[r]*1e-6);
    }
    for (int r=1;r<=7;r++) *totalNs+=trials[r];
    qsort(trials+1,7,sizeof *trials,compareTime);
    return (Timing){trials[4]*1e-6, blocks*sizeof block/MiB*1e9/trials[4]};
}

int main(int argc, char **argv) {
    if (argc>2 || !isatty(1) || ioctl(1,TIOCGWINSZ,&size) || tcgetattr(0,&saved)) {
        fprintf(stderr,"Run in a fresh terminal window: %s [output-directory]\n",argv[0]);
        return 1;
    }
    pid=host();
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    msPerTick=(double)tb.numer/tb.denom/1e6;
    char path[PATH_MAX], app[64]="terminal";
    if (pid>0) proc_name(pid,app,sizeof app);
    const char *dir=argc==2 ? argv[1] : getenv("TMPDIR");
    if (snprintf(path,sizeof path,"%s/%s-XXXXXX.csv",dir ?: "/tmp",app)>=(int)sizeof path) return 1;
    int fd=mkstemps(path,4);
    if (fd<0 || !(report=fdopen(fd,"w"))) { perror("report"); return 1; }
    fputs("cols,rows,stage,run,bytes,elapsed_ms,cpu_total_ms,footprint_bytes,rss_bytes,lifetime_peak_bytes\n",report);
    struct termios mode = saved;
    mode.c_lflag &= ~(ICANON|ECHO);
    mode.c_oflag &= ~OPOST;
    mode.c_cc[VMIN] = 0;
    mode.c_cc[VTIME] = 30;
    signal(SIGINT,stop);
    signal(SIGTERM,stop);
    atexit(restore);
    if (tcsetattr(0,TCSANOW,&mode)) return 1;
    syncCursor();
    usleep(500000);
    sample("idle",0,0,0);
    sleep(1);
    sample("idle",1,0,1000);
    uint64_t latency[101];
    for (int i=0; i<101; i++) {
        uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        syncCursor();
        latency[i] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
    }
    qsort(latency,101,sizeof *latency,compareTime);
    sample("median",0,0,latency[50]*1e-6);
    sample("p95",0,0,latency[95]*1e-6);
    uint64_t totalNs=0;
    Timing ascii=burst("ascii","",128,&totalNs);
    Timing color=burst("color","\033[1;32mPASS\033[0m \033[34mfile.c\033[0m ",64,&totalNs);
    Timing utf8=burst("utf8","café 日本語 Δοκιμή → ",32,&totalNs);
    sleep(2);
    sample("end",0,0,2000);
    if (fclose(report)) { perror("report"); return 1; }
    restore();
    printf("\033[H\033[2J%s %dx%d, cursor median %.1f us, p95 %.1f us\n",app,size.ws_col,size.ws_row,latency[50]/1000.,latency[95]/1000.);
    printf("Results saved to %s\n",path);
    printf("Median MiB/s (7 runs): ASCII %.2f, color %.2f, UTF-8 %.2f\n",ascii.rate,color.rate,utf8.rate);
    printf("Median ms per burst: ASCII %.2f, color %.2f, UTF-8 %.2f\n",ascii.ms,color.ms,utf8.ms);
    printf("Total for 21 timed bursts (24.5 MiB): %.2f ms\n",totalNs*1e-6);
}
