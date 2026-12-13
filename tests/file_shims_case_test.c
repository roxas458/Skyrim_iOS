// Exercise the actual Win32 file shims against real case-sensitive host files.
#include <signal.h>
#include <sys/resource.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "shims.h"
uint8_t *MEM;
_Thread_local uint32_t host_last_error;
extern const ShimTable file_shims;
void file_close_obj(void *obj);
static unsigned save_notifications, load_notifications, copy_notifications;
void skse_cosave_notify_copy(const char *a, const char *b){(void)a; (void)b; copy_notifications++;}
// Simulate the precise interleaving between obtaining the file and entering read().
static uint32_t close_on_read;
uint64_t host_io_in(uint32_t bytes) {
    (void)bytes;
    if (close_on_read) { handle_close(close_on_read); close_on_read = 0; }
    return 0;
}
static int contents(const char *name, const char *expected) {
    char buf[128];
    FILE *f = fopen(name, "rb");
    if (!f) return 0;
    size_t n = fread(buf, 1, sizeof buf, f);
    fclose(f);
    return strlen(expected) == n && !memcmp(buf, expected, n);
}
static char last_save_path[1024];
void skse_cosave_notify_save(const char *path){save_notifications++;snprintf(last_save_path,sizeof last_save_path,"%s",path);}
void skse_cosave_notify_load(const char *path){load_notifications++;snprintf(last_save_path,sizeof last_save_path,"%s",path);}
static void *objects[32];
static int types[32];
uint32_t handle_new(int type,void *object){for(int i=1;i<32;i++)if(!objects[i]){objects[i]=object;types[i]=type;return i;}abort();}
void *handle_get(uint32_t h,int type){return h<32&&types[h]==type?objects[h]:NULL;}
int handle_type(uint32_t h){return h<32?types[h]:0;}
void handle_close(uint32_t h){if(h<32&&objects[h]){if(types[h]==H_FILE){file_close_obj(objects[h]);}objects[h]=NULL;types[h]=0;}}
static uint32_t call(const char *name,const uint32_t *args,int count){
    CPU c={0};SETREG(&c,R_ESP,0x1000);P32(0x1000,0xabc);
    for(int i=0;i<count;i++)P32(0x1004+4*i,args[i]);
    for(int i=0;i<file_shims.count;i++)if(!strcmp(file_shims.list[i].name,name)){file_shims.list[i].fn(&c);return REG(&c,R_EAX);}
    abort();
}
static uint32_t str(const char *s){static uint32_t at=0x10000;uint32_t p=at;strcpy((char *)MEM+p,s);at+=(uint32_t)strlen(s)+1;return p;}
static uint32_t wide(const char *s){static uint32_t at=0x20000;uint32_t p=at;do{uint16_t w=(uint8_t)*s;memcpy(MEM+at,&w,2);at+=2;}while(*s++);return p;}
static int failed;
static void check(const char *name,int good){printf("%s: %s\n",good?"PASS":"FAIL",name);failed+=!good;}
int main(int argc,char **argv){
    if(argc!=2||chdir(argv[1]))return 2;setenv("FNV_ROOT",argv[1],1);MEM=calloc(1,1<<20);
    uint32_t a[]={str("data\\skyrim - misc.bsa"),0x80000000,0,0,3,0,0};
    uint32_t h=call("CreateFileA",a,7);check("CreateFileA mixed directory and basename",h!=0xffffffffu);
    if(h!=0xffffffffu){uint32_t r[]={h,0x30000,6,0x31000,0};check("ReadFile original content",call("ReadFile",r,5)&&G32(0x31000)==6&&!memcmp(MEM+0x30000,"marker",6));handle_close(h);}
    uint32_t at[]={str("DATA\\SKYRIM - MISC.BSA")};check("GetFileAttributesA case aliases",call("GetFileAttributesA",at,1)!=0xffffffffu);
    uint32_t ini[]={str("archive"),str("sresourcearchivelist"),str("missing"),0x32000,256,str("c:\\games\\skyrim\\userdocuments\\my games\\skyrim\\Skyrim.ini")};
    call("GetPrivateProfileStringA",ini,6);check("INI drive path, component and key case",!strcmp((char *)MEM+0x32000,"example.bsa"));
    uint32_t find[]={str("dAtA\\*.BSA"),0x33000};uint32_t fh=call("FindFirstFileA",find,2);check("FindFirstFileA mixed parent and pattern",fh!=0xffffffffu);if(fh!=0xffffffffu){uint32_t cl[]={fh};call("FindClose",cl,1);}
    uint32_t w[]={wide("C:\\Games\\SKYRIM\\DATA\\New.txt"),0x40000000,0,0,2,0,0};h=call("CreateFileW",w,7);check("CreateFileW resolves existing parents for new files",h!=0xffffffffu);if(h!=0xffffffffu)handle_close(h);
    uint32_t reopen[]={str("data\\NEW.TXT"),0x80000000,0,0,3,0,0};h=call("CreateFileA",reopen,7);check("Reopen new file with alternate case",h!=0xffffffffu);if(h!=0xffffffffu)handle_close(h);
    char path[1024];host_path("DATA\\not-present.bin",path,sizeof path);check("Missing leaf remains missing",access(path,F_OK)!=0);
    uint32_t save[]={str("Data\\RuntimeFixture.ess"),0x40000000,0,0,2,0,0};
    h=call("CreateFileA",save,7);check("create save fixture",h!=0xffffffffu);
    if(h!=0xffffffffu){
        memcpy(MEM+0x30000,"save",4);
        uint32_t wr[]={h,0x30000,4,0x31000,0};
        check("save write succeeds",call("WriteFile",wr,5)&&G32(0x31000)==4);
        handle_close(h);
        check("save path survives close for SKSE notification",save_notifications==1&&strstr(last_save_path,"RuntimeFixture.ess")!=NULL);
    }
    save[1]=0x80000000;save[4]=3;
    h=call("CreateFileA",save,7);check("reopen save fixture",h!=0xffffffffu);
    if(h!=0xffffffffu){
        uint32_t rd[]={h,0x30000,4,0x31000,0};
        check("save read and SKSE load notification",call("ReadFile",rd,5)&&G32(0x31000)==4&&load_notifications==1&&!memcmp(MEM+0x30000,"save",4));
        check("EOF reports zero bytes",call("ReadFile",rd,5)&&G32(0x31000)==0);
        handle_close(h);
    }
    uint32_t flush[] = {h};
    check("flush rejects closed file", !call("FlushFileBuffers",flush,1) && host_last_error==6);
    h=call("CreateFileA",save,7);
    if (h==0xffffffffu) abort();
    close_on_read=h;
    uint32_t pin[]={h,0x30000,4,0x31000,0};
    check("in-flight read survives CloseHandle and releases on return",
          call("ReadFile",pin,5) && G32(0x31000)==4 && load_notifications==2 &&
          !handle_type(h) && !memcmp(MEM+0x30000,"save",4));
    uint32_t cp[]={save[0],str("Data\\Backup.ess"),1};
    check("exclusive copy publishes complete file",call("CopyFileA",cp,3) &&
          contents("Data/Backup.ess","save") && copy_notifications==1);
    check("exclusive copy reports existing destination",!call("CopyFileA",cp,3) &&
          host_last_error==80 && copy_notifications==1);
    uint32_t same[]={save[0],str("data\\runtimefixture.ESS"),0};
    check("copy to same inode retains original",!call("CopyFileA",same,3) &&
          contents("Data/RuntimeFixture.ess","save") && copy_notifications==1);
    uint32_t directory[]={str("Data"),cp[1],0};
    check("directory is not a valid copy source",!call("CopyFileA",directory,3) &&
          contents("Data/Backup.ess","save") && copy_notifications==1);
    ini[4]=0; MEM[ini[3]]=0x55;
    check("zero-size profile read leaves output untouched",
          !call("GetPrivateProfileStringA",ini,6) && MEM[ini[3]]==0x55);
    FILE *config=fopen("Data/config.ini","w");
    if (!config) abort();
    fputs("[Video]\nscale=1",config);
    if (fclose(config)) abort();
    uint32_t cfg[]={str("Video"),str("fps"),str("30"),str("data\\config.ini")};
    check("profile insert after missing final newline",call("WritePrivateProfileStringA",cfg,4) &&
          contents("Data/config.ini","[Video]\nscale=1\nfps=30\n"));
    cfg[2]=str("60");
    check("profile replacement",call("WritePrivateProfileStringA",cfg,4) &&
          contents("Data/config.ini","[Video]\nscale=1\nfps=60\n"));
    cfg[2]=0;
    check("profile deletion",call("WritePrivateProfileStringA",cfg,4) &&
          contents("Data/config.ini","[Video]\nscale=1\n"));

    // Force short and failed writes with a per-process limit, without filling a disk.
    struct rlimit original;
    if (getrlimit(RLIMIT_FSIZE,&original)) abort();
    struct rlimit limit=original;limit.rlim_cur=2;
    signal(SIGXFSZ,SIG_IGN);
    if (setrlimit(RLIMIT_FSIZE,&limit)) abort();
    cfg[2]=str("45"); cp[2]=0;
    check("failed profile write preserves prior file",!call("WritePrivateProfileStringA",cfg,4) &&
          contents("Data/config.ini","[Video]\nscale=1\n"));
    check("failed overwrite preserves old save without notifying plugins",!call("CopyFileA",cp,3) &&
          contents("Data/Backup.ess","save") && copy_notifications==1);
    uint32_t partial[]={str("Data\\Partial.ess"),0x40000000,0,0,2,0,0};
    h=call("CreateFileA",partial,7);
    if (h==0xffffffffu) abort();
    uint32_t wr[]={h,0x30000,4,0x31000,0};
    check("short disk write reports bytes and failure",!call("WriteFile",wr,5) &&
          G32(0x31000)<=2 && host_last_error==112);
    handle_close(h);
    check("partial write skips cosave notification",save_notifications==1);
    if (setrlimit(RLIMIT_FSIZE,&original)) abort();
    h=call("CreateFileA",partial,7);
    if (h==0xffffffffu) abort();
    uint32_t async[]={h,0x30000,4,0x32000,0};
    memset(MEM+0x32000,0,20);
    flush[0]=h;
    check("overlapped write and flush succeed",call("WriteFileEx",async,5) &&
          G32(0x32004)==4 && call("FlushFileBuffers",flush,1));
    handle_close(h);
    check("successful overlapped write notifies once",save_notifications==2 &&
          contents("Data/Partial.ess","save"));
    free(MEM);return failed?1:0;
}
