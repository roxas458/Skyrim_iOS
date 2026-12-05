#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct { unsigned fps, height, preset, apply; } IOSPerfConfig;
typedef struct { uint64_t last, sum, max, present_sum, count, failures; } IOSPerfStats;
IOSPerfConfig ios_perf_parse(const char *profile);
uint64_t ios_perf_wait_ns(uint64_t elapsed,unsigned fps);
void ios_perf_sample(IOSPerfStats *s,uint64_t now,uint64_t present_ns,int failed);
void ios_perf_load(const char *save_dir);
IOSPerfConfig ios_perf_config(void);
void ios_perf_present(uint64_t present_ns,int failed);
void ios_perf_reset(void);
uint64_t ios_perf_now_ns(void);
#ifdef __cplusplus
}
#endif
