#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Local-only private game session evidence. Inactive until explicitly opened. */
int ios_gameplay_begin(const char *save_dir);
void ios_gameplay_event(const char *event,int64_t a,int64_t b);
void ios_gameplay_present(int failed);
void ios_gameplay_end(int exit_code);
#ifdef __cplusplus
}
#endif
