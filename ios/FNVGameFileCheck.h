#pragma once
#include <stdint.h>
#include <string.h>

// The on-device inventory reads at most 36 bytes per archive. These checks
// catch truncated tables and incompatible containers without inflating assets.
static inline uint32_t fnv_file_u32(const uint8_t *p) {
    return p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline int fnv_le_archive_header(const uint8_t *header, size_t read_size, uint64_t size) {
    if (!header || read_size < 36 || size < 36 || memcmp(header, "BSA\0", 4) ||
        fnv_file_u32(header + 4) != 104) return 0;
    uint64_t offset = fnv_file_u32(header + 8);
    uint64_t folders = fnv_file_u32(header + 16), files = fnv_file_u32(header + 20);
    uint64_t names = (uint64_t)fnv_file_u32(header + 24) + fnv_file_u32(header + 28);
    return offset >= 36 && folders && files && offset + 16 * (folders + files) + names <= size;
}

static inline int fnv_le_master_header(const uint8_t *header, size_t read_size, uint64_t size) {
    if (!header || read_size < 30 || size < 30 || memcmp(header, "TES4", 4)) return 0;
    uint64_t payload = fnv_file_u32(header + 4);
    uint32_t form = header[20] | ((uint32_t)header[21] << 8);
    return payload >= 18 && payload + 24 <= size && form <= 43 &&
           !memcmp(header + 24, "HEDR", 4) && header[28] == 12 && header[29] == 0;
}
