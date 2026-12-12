#pragma once
#include <stdint.h>
#include <string.h>

// D3D9 triangle fans supply count+2 source elements. Metal consumes
// count*3 indices after expansion. Never read the expanded size from the guest.
static inline int skyrim_primitive_elements(uint32_t prim, uint32_t count, uint32_t *n) {
    if (!count) return 0;
    uint64_t elements = count;
    switch (prim) {
    case 1: break;
    case 2: elements *= 2; break;
    case 3: elements++; break;
    case 4: elements *= 3; break;
    case 5: elements += 2; break;
    case 6:
        if (count > UINT32_MAX / 12) return 0;
        elements += 2;
        break;
    default: return 0;
    }
    if (elements > UINT32_MAX) return 0;
    *n = (uint32_t)elements;
    return 1;
}

// The input may be unaligned and may use either D3DFMT_INDEX16 or INDEX32.
static inline uint32_t skyrim_fan_element(const uint8_t *src, unsigned size, uint32_t i) {
    if (!src) return i;
    uint32_t value = 0;
    memcpy(&value, src + (size_t)i * size, size);
    return value;
}

static inline void skyrim_expand_fan(uint32_t *dst, const uint8_t *src, unsigned size, uint32_t count) {
    uint32_t center = skyrim_fan_element(src, size, 0);
    uint32_t previous = skyrim_fan_element(src, size, 1);
    for (uint32_t i = 0; i < count; ++i) {
        *dst++ = center;
        *dst++ = previous;
        previous = skyrim_fan_element(src, size, i + 2);
        *dst++ = previous;
    }
}

static inline int skyrim_guest_span(uint32_t data, uint32_t n, uint32_t size) {
    uint64_t bytes = (uint64_t)n * size;
    return data && bytes && bytes <= (1ull << 32) - data;
}

static inline int skyrim_index_span(uint32_t len, uint32_t start, uint32_t count, uint32_t size) {
    return ((uint64_t)start + count) * size <= len;
}
