// Exercise the real loader without dispatching a single guest instruction.
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
static int fail_alloc, short_read;
static void *loader_malloc(size_t n) { return fail_alloc ? NULL : malloc(n); }
static size_t loader_fread(void *p, size_t size, size_t count, FILE *file) {
    return fread(p, size, count - (short_read && count), file);
}
#define malloc loader_malloc
#define fread loader_fread
#include "host.c"
#undef malloc
#undef fread

ShimFn host_find_shim(const char *dll, const char *name) {
    (void)dll; (void)name;
    return NULL;
}
static void put32(uint8_t *d, unsigned offset, uint32_t v) { memcpy(d + offset, &v, 4); }
static void put16(uint8_t *d, unsigned offset, uint16_t v) { memcpy(d + offset, &v, 2); }

int main(int argc, char **argv) {
    assert(argc == 2);
    enum { base=0x10000, opt=0x80+24, section=opt+224, body=512, rva=0x1000 };
    uint8_t d[1024] = {0};
    MEM = calloc(1, base + 0x2000);
    assert(MEM);
    memcpy(d,"MZ",2); put32(d,0x3c,0x80); memcpy(d+0x80,"PE",2);
    put16(d,0x84,0x14c); put16(d,0x86,1); put16(d,0x94,224);
    put16(d,opt,0x10b); put32(d,opt+16,rva); put32(d,opt+28,base);
    put32(d,opt+56,0x2000); put32(d,opt+60,body); put32(d,opt+92,16);
    put32(d,section+8,512); put32(d,section+12,rva);
    put32(d,section+16,512); put32(d,section+20,body);
    d[body]=42;
    for (size_t size=0;size<sizeof d;size++) assert(!map_pe(d,size));
    assert(map_pe(d,sizeof d)==base+rva && MEM[base+rva]==42 && bind_imports(base));
    assert(!load_pe(argv[1]));
    FILE *f=fopen(argv[1],"wb");
    assert(f && fwrite(d,1,80,f)==80 && !fclose(f));
    assert(!load_pe(argv[1]));
    f=fopen(argv[1],"wb");
    assert(f && fwrite(d,1,sizeof d,f)==sizeof d && !fclose(f));
    fail_alloc=1; assert(!load_pe(argv[1])); fail_alloc=0;
    short_read=1; assert(!load_pe(argv[1])); short_read=0;
    assert(load_pe(argv[1])==base+rva);
    put32(d,section+12,0x1fff); assert(!map_pe(d,sizeof d)); put32(d,section+12,rva);
    put32(d,opt+96+9*8,rva+128);
    put32(d,body+128,base+rva); put32(d,body+132,base+rva+4);
    put32(d,body+136,base+rva+168); put32(d,body+144,12);
    fail_alloc=1; assert(!map_pe(d,sizeof d)); fail_alloc=0;
    assert(map_pe(d,sizeof d)==base+rva && host_tls_template_size==4 &&
           host_tls_block_size==16 && host_tls_template[0]==42);
    free(host_tls_template); host_tls_template=NULL;
    put32(d,body+132,base+rva-1);
    assert(!map_pe(d,sizeof d)); put32(d,opt+96+9*8,0);
    put32(d,opt+96+8,rva+32); put32(d,body+32,rva+256);
    put32(d,body+44,rva+224); put32(d,body+48,rva+320);
    memcpy(d+body+224,"example.dll",12); put32(d,body+256,rva+384);
    memcpy(d+body+386,"Example",8);
    assert(map_pe(d,sizeof d) && bind_imports(base));
    assert(host_import_count==1 && !strcmp(host_imports[0].name,"Example") &&
           rd32(base+rva+320)==IMPORT_THUNK_BASE);
    host_import_count=MAX_IMPORTS;
    assert(map_pe(d,sizeof d) && !bind_imports(base));
    host_import_count=0; put32(d,body+44,0x2000);
    assert(map_pe(d,sizeof d) && !bind_imports(base));
    free(MEM);
    puts("PASS: file errors, 1024 incomplete images, section bounds, TLS, import binding and capacity");
    return 0;
}
