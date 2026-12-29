#import "Session.h"
#include <termios.h>
#include <unistd.h>
#include <sys/resource.h>
#include <assert.h>
typedef unsigned long long U;
static char payload[6][524288];static size_t sizes[6];
static void echoChild(void){
 struct termios term;tcgetattr(0,&term);cfmakeraw(&term);tcsetattr(0,TCSANOW,&term);
 char c;write(1,"@",1);
 while(read(0,&c,1)==1){
 if(c=='X')write(1,&c,1);
 else {int k=c-'0';if(k<0||k>=6)_exit(2);for(size_t i=0;i<sizes[k];){ssize_t n=write(1,payload[k]+i,sizes[k]-i);if(n<1)_exit(1);i+=n;}}
 }_exit(0);
}
#define execl(...) echoChild()
#import "Session.m"
static U stamp(void){return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);}
static int count,left,phase,k;
static U start,cpuStart,keys[30];
@interface Reader:Session
@property int idx;
@property size_t received;
@end
static Reader *all[30];
static void next(void){
 int c=getchar();if(c==EOF){for(int i=0;i<count;i++)[all[i] close];exit(0);}
 k=c-'0';assert(k>=0&&k<6);phase=1;left=count;
 for(int i=0;i<count;i++){Reader*r=all[i];Terminal*t=r.terminal;terminalFree(t);terminalInit(t,24,80);vterm_output_set_callback(t->vt,output,(__bridge void*)r);r.received=0;}
 for(int i=0;i<count;i++){keys[i]=stamp();[all[i] send:@"X"];}
}
static void request(void){
 phase=2;left=count;NSString*s=@[@"0",@"1",@"2",@"3",@"4",@"5"][k];
 cpuStart=clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID);start=stamp();
 for(int i=0;i<count;i++)[all[i] send:s];
}
@implementation Reader
-(void)consume:(NSData*)chunk eof:(BOOL)eof{
 assert(!eof);[super consume:chunk eof:eof];
 if(!phase){assert(chunk.length==1);if(!--left){puts("ready");fflush(stdout);dispatch_async(dispatch_get_main_queue(),^{next();});}return;}
 if(phase==1){
 assert(chunk.length==1&&terminalCell(self.terminal,0,0).chars[0]=='X');keys[self.idx]=stamp()-keys[self.idx];
 if(!--left)dispatch_async(dispatch_get_main_queue(),^{request();});return;}
 assert(self.received+chunk.length<=sizes[k]);
 assert(memcmp(chunk.bytes,payload[k]+self.received,chunk.length)==0);
 self.received+=chunk.length;
 if(self.received<sizes[k]||--left)return;
 U wall=stamp()-start, cpu=clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)-cpuStart;
 struct rusage r;getrusage(RUSAGE_SELF,&r);printf("%llu %llu %ld",wall,cpu,r.ru_maxrss);
 for(int i=0;i<count;i++)printf(" %llu",keys[i]);
 for(int i=0;i<count;i++){Terminal*t=all[i].terminal;VTermPos p;vterm_state_get_cursorpos(t->state,&p);printf(" %d %d %d",p.row,p.col,t->history);}
 puts("");fflush(stdout);dispatch_async(dispatch_get_main_queue(),^{next();});
}
@end
int main(int argc,char**argv){@autoreleasepool{
 count=left=atoi(argv[1]);assert(count==1||count==8||count==10||count==30);
 for(int i=0;i<6;i++){FILE*f=fopen((const char*[]){"rec/less","rec/vim","rec/top","rec/git","rec/help","rec/json"}[i],"r");assert(f);sizes[i]=fread(payload[i],1,sizeof payload[i],f);assert(sizes[i]&&feof(f));fclose(f);}
 for(int i=0;i<count;i++){NSError*e=nil;all[i]=[[Reader alloc]initWithRows:24 cols:80 directory:nil view:nil error:&e];assert(all[i]);all[i].idx=i;}
 dispatch_main();
}}
