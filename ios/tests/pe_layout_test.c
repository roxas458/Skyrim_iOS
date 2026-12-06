/* Test the actual iOS loader's layout gate with independent PE32 headers. */
#include "ios_pe_layout.h"
#include <assert.h>
#include <stdio.h>
static void w16(uint8_t *b,unsigned p,uint16_t v){b[p]=v;b[p+1]=v>>8;}
static void w32(uint8_t *b,unsigned p,uint32_t v){w16(b,p,v);w16(b,p+2,v>>16);}
static void fixture(uint8_t *b) {
    memset(b,0,1024);b[0]='M';b[1]='Z';w32(b,60,128);
    memcpy(b+128,"PE\0\0",4);w16(b,132,0x14c);w16(b,134,1);
    w16(b,148,224);w16(b,150,0x102);w16(b,152,0x10b);
    w32(b,168,0x1000);w32(b,180,0x400000);
    w32(b,208,0x2000);w32(b,212,0x200);w32(b,244,16);
    memcpy(b+376,".test",5);w32(b,384,0x200);w32(b,388,0x1000);
    w32(b,392,0x200);w32(b,396,0x200);b[512]=0xc3;
}
int main(void) {
    uint8_t b[1024];fixture(b);assert(!ios_pe_layout(b,sizeof b,0,0));
    assert(ios_pe_layout(b,63,0,0));assert(ios_pe_layout(b,513,0,0));
    assert(ios_pe_layout(b,sizeof b,0,1));
    fixture(b);w32(b,60,0xffffffff);assert(ios_pe_layout(b,sizeof b,0,0));
    fixture(b);w32(b,208,0x80000000);assert(ios_pe_layout(b,sizeof b,0,0));
    fixture(b);w32(b,396,0xfffffff0);assert(ios_pe_layout(b,sizeof b,0,0));
    fixture(b);w32(b,168,0x1800);assert(ios_pe_layout(b,sizeof b,0,0));
    fixture(b);w32(b,256,0x1ff0);w32(b,260,40);assert(ios_pe_layout(b,sizeof b,0,0));
    fixture(b);memcpy(b+376,".bind",6);assert(ios_pe_layout(b,sizeof b,0,0));
    puts("PASS: actual iOS PE layout gate rejects invalid bounds, type and protected sections");
    return 0;
}
