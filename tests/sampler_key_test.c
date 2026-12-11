#include "sampler_key.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(void) {
    uint32_t a[16] = {0}, b[16] = {0};
    a[1]=0; b[1]=99; a[5]=2; b[5]=4; a[7]=3; b[7]=7;
    a[10]=8; b[10]=16;
    SkyrimSamplerKey x=skyrim_sampler_key(a,0), y=skyrim_sampler_key(b,0);
    assert(!memcmp(&x,&y,sizeof x));
    assert(skyrim_sampler_hash(&x)==skyrim_sampler_hash(&y));
    assert(x.address_s==1 && x.mag_linear==1 && x.mip==2 && x.anisotropy==1);
    a[5]=3; a[10]=99; x=skyrim_sampler_key(a,0);
    assert(x.anisotropy==16);
    a[10]=0; assert(skyrim_sampler_key(a,0).anisotropy==1);
    a[5]=0; a[6]=0;
    x=skyrim_sampler_key(a,1);
    assert(x.mag_linear && x.min_linear && x.compare);
    y=skyrim_sampler_key(a,0);
    assert(memcmp(&x,&y,sizeof x));
    a[1]=3; assert(skyrim_sampler_key(a,0).address_s==3);
    puts("PASS: effective sampler state normalization and bounded anisotropy");
    return 0;
}
