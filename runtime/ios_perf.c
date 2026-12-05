#include "ios_perf.h"
#include <string.h>
#include <stdio.h>
#include <time.h>
#include <errno.h>
#include <inttypes.h>
static IOSPerfConfig config={30,540,0,0};
static IOSPerfStats stats;
static uint64_t deadline_base;
IOSPerfConfig ios_perf_parse(const char *profile) {
    IOSPerfConfig c={30,540,0,0};
    if(!profile) return c;
    if(!strcmp(profile,"battery")) c=(IOSPerfConfig){30,360,0,1};
    else if(!strcmp(profile,"balanced")) c=(IOSPerfConfig){30,540,0,1};
    else if(!strcmp(profile,"quality")) c=(IOSPerfConfig){30,720,1,1};
    else if(!strcmp(profile,"smooth")) c=(IOSPerfConfig){60,540,0,1};
    return c;
}
uint64_t ios_perf_wait_ns(uint64_t elapsed,unsigned fps) {
    if(fps!=30 && fps!=60) return 0;
    uint64_t target=UINT64_C(1000000000)/fps;
    return elapsed<target?target-elapsed:0;
}
void ios_perf_sample(IOSPerfStats *s,uint64_t now,uint64_t present_ns,int failed) {
    if(failed) ++s->failures;
    if(s->last && now>s->last && now-s->last<=UINT64_C(2000000000)) {
        uint64_t delta=now-s->last;
        s->sum+=delta;if(delta>s->max)s->max=delta;
        s->present_sum+=present_ns;++s->count;
    }
    s->last=now;
}
uint64_t ios_perf_now_ns(void) {
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC,&t)!=0)return 0;
    return (uint64_t)t.tv_sec*UINT64_C(1000000000)+(uint64_t)t.tv_nsec;
}
void ios_perf_load(const char *save_dir) {
    char path[1200], name[32]={0};
    int n=snprintf(path,sizeof path,"%s/performance.cfg",save_dir);
    if(n>0 && (size_t)n<sizeof path) {
        FILE *f=fopen(path,"r");
        if(f) {if(fscanf(f,"%31s",name)!=1)name[0]=0;fclose(f);}
    }
    config=ios_perf_parse(name);
    fprintf(stderr,"perf: profile=%s cap=%u height=%u preset=%u apply=%u\n",name[0]?name:"default",config.fps,config.height,config.preset,config.apply);
}
IOSPerfConfig ios_perf_config(void) {return config;}
void ios_perf_reset(void) {memset(&stats,0,sizeof stats);deadline_base=0;}
void ios_perf_present(uint64_t present_ns,int failed) {
    uint64_t now=ios_perf_now_ns();
    if(!now)return;
    if(deadline_base && now>=deadline_base) {
        uint64_t wait=ios_perf_wait_ns(now-deadline_base,config.fps);
        struct timespec d={(time_t)(wait/1000000000),(long)(wait%1000000000)};
        while(wait && nanosleep(&d,&d)<0 && errno==EINTR){}
    }
    now=ios_perf_now_ns();if(!now)return;
    deadline_base=now;
    ios_perf_sample(&stats,now,present_ns,failed);
    if(stats.count>=120) {
        fprintf(stderr,"perf: frames=%" PRIu64 " avg_fps=%.2f avg_ms=%.2f max_ms=%.2f present_cpu_ms=%.2f failures=%" PRIu64 "\n",
            stats.count,1e9*(double)stats.count/stats.sum,(double)stats.sum/stats.count/1e6,
            (double)stats.max/1e6,(double)stats.present_sum/stats.count/1e6,stats.failures);
        stats=(IOSPerfStats){.last=now};
    }
}
