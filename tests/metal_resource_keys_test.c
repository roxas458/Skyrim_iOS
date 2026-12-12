#include "metal_resource_keys.h"
#include "metal_geometry.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(void) {
    uint32_t n=0, list[9];
    assert(skyrim_primitive_elements(6,3,&n) && n==5);
    assert(!skyrim_primitive_elements(4,UINT32_MAX,&n));
    assert(!skyrim_primitive_elements(6,UINT32_MAX/12+1,&n));
    assert(!skyrim_primitive_elements(5,UINT32_MAX,&n));
    assert(skyrim_primitive_elements(4,2,&n) && n==6);
    skyrim_expand_fan(list,NULL,0,3);
    assert(!memcmp(list,(uint32_t[]){0,1,2,0,2,3,0,3,4},sizeof list));
    uint16_t src16[]={3,4,0,2,1};
    skyrim_expand_fan(list,(const uint8_t *)src16,2,3);
    assert(!memcmp(list,(uint32_t[]){3,4,0,3,0,2,3,2,1},sizeof list));
    uint32_t src32[]={70000,2,3,4,5};
    skyrim_expand_fan(list,(const uint8_t *)src32,4,3);
    assert(!memcmp(list,(uint32_t[]){70000,2,3,70000,3,4,70000,4,5},sizeof list));
    assert(skyrim_guest_span(0xfffffff0,4,4) && !skyrim_guest_span(0xfffffff1,4,4));
    assert(!skyrim_guest_span(42,UINT32_MAX,4));
    assert(skyrim_index_span(12,1,5,2) && !skyrim_index_span(12,1,6,2));
    assert(!skyrim_index_span(12,UINT32_MAX,2,4));
    puts("PASS: Metal fan expansion, guest upload and index ranges");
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
