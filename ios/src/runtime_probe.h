#ifndef SKYRIM_IOS_RUNTIME_PROBE_H
#define SKYRIM_IOS_RUNTIME_PROBE_H
#include <stddef.h>
typedef struct {
    int arm64;
    size_t page_size;
    int address_space_ok;
    int read_write_ok;
    int error_code;
} SkyrimIOSProbe;
SkyrimIOSProbe skyrim_ios_probe(void);
#endif
