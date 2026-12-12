#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>

// Base upload storage only, not a limit on the game's total memory.
// Keep desktop behavior unchanged; caller applies this only to iOS devices.
static inline uint32_t skyrim_ios_ring_capacity(uint64_t physical_memory) {
    if (!physical_memory || physical_memory <= 5ull * (1ull << 30)) return 64u << 20;
    if (physical_memory <= 7ull * (1ull << 30)) return 128u << 20;
    return 192u << 20;
}

// Retry a complete set of three rings at a smaller capacity. A probe
// already starts below the game minimum. Zero means no more retries.
static inline uint32_t skyrim_smaller_ring(uint32_t capacity) {
    return capacity > (16u << 20) ? capacity / 2 : 0;
}

#define SKYRIM_TEXTURE_SCRATCH_LIMIT (4u << 20)
typedef struct {
    uint8_t *cached;
    size_t capacity;
} SkyrimTextureScratch;

// Only one synchronous checkout at a time (renderer lock).
static inline uint8_t *skyrim_texture_scratch_get(SkyrimTextureScratch *s, size_t size) {
    if (!size) size = 1;
    if (size > SKYRIM_TEXTURE_SCRATCH_LIMIT) return malloc(size);
    if (size > s->capacity) {
        uint8_t *next = realloc(s->cached, size);
        if (!next) return NULL;
        s->cached = next; s->capacity = size;
    }
    return s->cached;
}
static inline void skyrim_texture_scratch_put(SkyrimTextureScratch *s, uint8_t *p) {
    if (p != s->cached) free(p);
}
static inline void skyrim_texture_scratch_clear(SkyrimTextureScratch *s) {
    free(s->cached); s->cached = NULL; s->capacity = 0;
}
