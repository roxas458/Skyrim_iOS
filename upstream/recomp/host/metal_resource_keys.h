#pragma once
#include <stdint.h>

// 256-byte alignment without addition overflow or a wrap into live data.
static inline int skyrim_upload_offset(uint32_t used, uint32_t bytes, uint32_t capacity, uint32_t *out) {
    uint64_t aligned = ((uint64_t)used + 255u) & ~(uint64_t)255u;
    if (aligned > capacity || bytes > capacity - aligned) return 0;
    *out = (uint32_t)aligned;
    return 1;
}

// Exact equality of effective depth/stencil state, not equality of a lossy hash.
typedef struct {
    uint32_t depth_enabled, depth_write, depth_func, stencil_enabled;
    uint32_t stencil_func, stencil_fail, depth_fail, stencil_pass, read_mask, write_mask;
} SkyrimDepthKey;

static inline SkyrimDepthKey skyrim_depth_key(const uint32_t *rs) {
    SkyrimDepthKey k = {0};
    k.depth_enabled = !!rs[7];
    if (k.depth_enabled) { k.depth_write = !!rs[14]; k.depth_func = rs[23]; }
    k.stencil_enabled = !!rs[52];
    if (k.stencil_enabled) {
        k.stencil_func=rs[56]; k.stencil_fail=rs[53]; k.depth_fail=rs[54];
        k.stencil_pass=rs[55]; k.read_mask=rs[58]; k.write_mask=rs[59];
    }
    return k;
}
static inline uint32_t skyrim_depth_hash(const SkyrimDepthKey *k) {
    const uint32_t fields[] = {k->depth_enabled,k->depth_write,k->depth_func,k->stencil_enabled,
        k->stencil_func,k->stencil_fail,k->depth_fail,k->stencil_pass,k->read_mask,k->write_mask};
    uint32_t h=2166136261u;
    for (unsigned i=0;i<10;i++) h=(h^fields[i])*16777619u;
    return h;
}
