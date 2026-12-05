#define _POSIX_C_SOURCE 200809L
#include "ios_perf.h"
#include <assert.h>
#include <stdio.h>
int main(void) {
 IOSPerfConfig c=ios_perf_parse("smooth");
 assert(c.fps==60&&c.height==540&&c.apply);
 c=ios_perf_parse("invalid");assert(c.fps==30&&!c.apply);
 c=ios_perf_parse("quality");assert(c.height==720&&c.preset==1);
 assert(ios_perf_wait_ns(10000000,30)==23333333);
 assert(!ios_perf_wait_ns(40000000,30));
 assert(!ios_perf_wait_ns(0,0));
 IOSPerfStats s={0};
 ios_perf_sample(&s,100000000,1000,0);
 ios_perf_sample(&s,130000000,2000,0);
 ios_perf_sample(&s,170000000,3000,1);
 assert(s.count==2&&s.sum==70000000&&s.max==40000000&&s.present_sum==5000&&s.failures==1);
 ios_perf_sample(&s,4000000000ULL,0,0);
 assert(s.count==2);
 puts("performance model tests passed");
}
