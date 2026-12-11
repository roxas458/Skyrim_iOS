#pragma once
#include <stdint.h>

typedef struct {
    uint32_t address_s, address_t, address_r, mag_linear, min_linear, mip, anisotropy, compare;
} SkyrimSamplerKey;

static inline uint32_t skyrim_sampler_address(uint32_t value) {
    return value >= 1 && value <= 5 ? value : 1;
}

static inline SkyrimSamplerKey skyrim_sampler_key(const uint32_t *ss, int compare) {
    uint32_t anisotropy = (ss[6] == 3 || ss[5] == 3) ? ss[10] : 1;
    if (!anisotropy) anisotropy = 1;
    if (anisotropy > 16) anisotropy = 16;
    return (SkyrimSamplerKey){
        skyrim_sampler_address(ss[1]), skyrim_sampler_address(ss[2]), skyrim_sampler_address(ss[3]),
        compare || ss[5] >= 2, compare || ss[6] >= 2,
        ss[7] > 2 ? 2 : ss[7], anisotropy, !!compare
    };
}

static inline uint32_t skyrim_sampler_hash(const SkyrimSamplerKey *k) {
    const uint32_t values[] = {k->address_s,k->address_t,k->address_r,k->mag_linear,k->min_linear,k->mip,k->anisotropy,k->compare};
    uint32_t h = 2166136261u;
    for (unsigned i = 0; i < 8; ++i) h = (h ^ values[i]) * 16777619u;
    return h;
}
