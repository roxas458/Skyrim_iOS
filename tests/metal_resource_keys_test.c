#include "metal_resource_keys.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(void) {
    uint32_t off=123;
    assert(skyrim_upload_offset(1,32,1024,&off)&&off==256);
    assert(skyrim_upload_offset(768,256,1024,&off)&&off==768);
    assert(!skyrim_upload_offset(769,1,1024,&off)&&off==768);
    assert(!skyrim_upload_offset(0,1025,1024,&off));
    assert(!skyrim_upload_offset(UINT32_MAX,1,UINT32_MAX,&off));
    assert(!skyrim_upload_offset(1025,0,1024,&off));
    uint32_t a[256]={0},b[256]={0};
    a[14]=1;b[23]=8;b[58]=0xffffffffu;
    SkyrimDepthKey x=skyrim_depth_key(a),y=skyrim_depth_key(b);
    assert(!memcmp(&x,&y,sizeof x));
    assert(skyrim_depth_hash(&x)==skyrim_depth_hash(&y));
    a[7]=b[7]=1;a[14]=b[14]=1;a[23]=b[23]=4;
    a[52]=b[52]=1;a[58]=0x100u;b[58]=0x200u;
    x=skyrim_depth_key(a);y=skyrim_depth_key(b);
    assert(memcmp(&x,&y,sizeof x));
    b[58]=a[58];b[59]=0x100u;
    y=skyrim_depth_key(b);assert(memcmp(&x,&y,sizeof x));
    b[59]=a[59];y=skyrim_depth_key(b);assert(!memcmp(&x,&y,sizeof x));
    puts("PASS: upload alignment, overflow and full depth/stencil state equality");
    return 0;
}
