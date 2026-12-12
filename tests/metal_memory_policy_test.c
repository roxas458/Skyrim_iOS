#include "metal_memory_policy.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(void) {
    assert(skyrim_ios_ring_capacity(0)==64u*1024*1024);
    assert(skyrim_ios_ring_capacity(4ull<<30)==64u*1024*1024);
    assert(skyrim_ios_ring_capacity(6ull<<30)==128u*1024*1024);
    assert(skyrim_ios_ring_capacity(8ull<<30)==192u*1024*1024);
    uint32_t size=skyrim_ios_ring_capacity(4ull<<30);
    assert((size=skyrim_smaller_ring(size))==(32u<<20));
    assert((size=skyrim_smaller_ring(size))==(16u<<20));
    assert(!skyrim_smaller_ring(size) && !skyrim_smaller_ring(4u<<20));
    SkyrimTextureScratch s={0};
    uint8_t *small=skyrim_texture_scratch_get(&s,128);
    assert(small && s.capacity==128);
    memset(small,0x5a,128);
    skyrim_texture_scratch_put(&s,small);
    assert(skyrim_texture_scratch_get(&s,64)==small);
    skyrim_texture_scratch_put(&s,small);
    uint8_t *big=skyrim_texture_scratch_get(&s,SKYRIM_TEXTURE_SCRATCH_LIMIT+1);
    assert(big && big!=small && s.capacity==128);
    memset(big,0x11,SKYRIM_TEXTURE_SCRATCH_LIMIT+1);
    assert(small[0]==0x5a);
    skyrim_texture_scratch_put(&s,big);
    uint8_t *max=skyrim_texture_scratch_get(&s,SKYRIM_TEXTURE_SCRATCH_LIMIT);
    assert(max && s.capacity==SKYRIM_TEXTURE_SCRATCH_LIMIT);
    skyrim_texture_scratch_put(&s,max);
    skyrim_texture_scratch_clear(&s);
    assert(!s.cached && !s.capacity);
    puts("PASS: device upload budgets and bounded reusable texture scratch");
    return 0;
}
