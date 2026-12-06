#define _POSIX_C_SOURCE 200809L
#include "ios_gameplay.h"
#include <stdio.h>
#include <inttypes.h>
#include <pthread.h>
#include <string.h>
#include <time.h>
static pthread_mutex_t lock=PTHREAD_MUTEX_INITIALIZER;
static FILE *stream;
static uint64_t start_ms,successes,failures;
static uint64_t now_ms(void) {
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC,&t))return 0;
    return (uint64_t)t.tv_sec*1000u+(uint64_t)t.tv_nsec/1000000u;
}
static void write_event(const char *event,int64_t a,int64_t b) {
    if(!stream)return;
    uint64_t now=now_ms(),elapsed=now>=start_ms?now-start_ms:0;
    fprintf(stream,"%" PRIu64 "\t%s\t%" PRId64 "\t%" PRId64 "\n",elapsed,event,a,b);
    fflush(stream);
}
int ios_gameplay_begin(const char *save_dir) {
    char path[1200];
    int n=snprintf(path,sizeof path,"%s/gameplay-events.tsv",save_dir);
    if(n<0||(size_t)n>=sizeof path)return 0;
    pthread_mutex_lock(&lock);
    if(stream)fclose(stream);
    stream=fopen(path,"w");
    successes=failures=0;
    start_ms=now_ms();
    if(stream) {
        fputs("skyrim-ios-gameplay-v1\n",stream);
        write_event("session",0,0);
    }
    int ok=stream!=NULL;
    pthread_mutex_unlock(&lock);
    return ok;
}
void ios_gameplay_event(const char *event,int64_t a,int64_t b) {
    if(!event||strpbrk(event,"\r\n\t"))return;
    pthread_mutex_lock(&lock);
    write_event(event,a,b);
    pthread_mutex_unlock(&lock);
}
void ios_gameplay_present(int failed) {
    pthread_mutex_lock(&lock);
    if(stream) {
        if(failed)++failures;else ++successes;
        if(!failed&&successes==1)write_event("first_present",1,0);
        if((failed&&failures==1)||(successes+failures)%120==0)
            write_event("present_totals",(int64_t)successes,(int64_t)failures);
    }
    pthread_mutex_unlock(&lock);
}
void ios_gameplay_end(int exit_code) {
    pthread_mutex_lock(&lock);
    if(stream) {
        write_event("present_totals",(int64_t)successes,(int64_t)failures);
        write_event("runtime_return",exit_code,0);
        fclose(stream);stream=NULL;
    }
    pthread_mutex_unlock(&lock);
}
