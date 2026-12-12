// Exercise actual DDS loading, surface pin/eviction, heap reuse and delayed destruction.
#include "FNVGuestMemory.h"
#include <stdlib.h>
#include <assert.h>
static int fail_copy, fail_growth;
static void *test_malloc(size_t n) { return fail_copy ? NULL : malloc(n); }
static void *test_realloc(void *ptr, size_t n) { return fail_growth ? NULL : realloc(ptr,n); }
#define malloc test_malloc
#define realloc test_realloc
#include "../upstream/recomp/host/d3d9.c"
#undef malloc
#undef realloc
// All DDS bytes must come from the in-memory fixture.
void host_path(const char *win, char *out, size_t n) {
    (void)win; (void)out; (void)n; abort();
}
#include <pthread.h>
static int backend_ready;
int d3d_backend_init(D3DState *state) {
    assert(state->width==960 && state->height==540);
    return backend_ready;
}
uint8_t *MEM;HostImport host_imports[MAX_IMPORTS];int host_import_count;
void rt_trap(CPU *c,int n,uint32_t a){(void)c;fprintf(stderr,"Unexpected trap %d at %#x\n",n,a);abort();}
extern const ShimTable d3dx_shims;
static uint32_t invoke(ShimFn fn,uint32_t *args,unsigned count){CPU c={0};uint32_t stack=gmalloc(128);SETREG(&c,R_ESP,stack);P32(stack,0xe68d00);for(unsigned i=0;i<count;i++)P32(stack+4+4*i,args[i]);fn(&c);uint32_t result=REG(&c,R_EAX);assert(REG(&c,R_ESP)==stack+4+4*count);gfree(stack);return result;}
static uint32_t source,source_bytes;
static void fixture(void){
    source_bytes=128;for(unsigned l=0;l<9;l++){unsigned w=256>>l,h=128>>l;if(!h)h=1;source_bytes+=w*h*4;}
    source=gmalloc(source_bytes);P32(source,FOURCC('D','D','S',' '));P32(source+4,124);P32(source+12,128);P32(source+16,256);P32(source+28,9);
    P32(source+76,32);P32(source+80,0x41);P32(source+88,32);P32(source+92,0xff0000);P32(source+96,0xff00);P32(source+100,0xff);P32(source+104,0xff000000);
    unsigned offset=128;for(unsigned l=0;l<9;l++){unsigned w=256>>l,h=128>>l;if(!h)h=1;unsigned bytes=w*h*4;memset(MEM+source+offset,0x40+l,bytes);offset+=bytes;}
}
static uint32_t load(void){uint32_t out=gmalloc(4),texture=0;for(int i=0;i<d3dx_shims.count;i++)if(!strcmp(d3dx_shims.list[i].name,"D3DXCreateTextureFromFileInMemory")){
    assert(invoke(d3dx_shims.list[i].fn,(uint32_t[]){0,source,source_bytes,out},4)==0);texture=G32(out);break;}
    gfree(out);assert(texture&&OBJ_KIND(texture)==K_TEX&&G32(OBJ_F(texture,T_LEVELS))==9);return texture;}
static void validate(uint32_t t){
    for(unsigned l=0;l<9;l++){uint32_t pitch,size,p=d3d9_texture_level_data(t,0,l,&pitch,&size);assert(p&&size);for(unsigned i=0;i<size;i++)assert(MEM[p+i]==0x40+l);}
    d3d9_texture_dirty(t);
}
int main(void){
    MEM=fnv_reserve_guest();assert(MEM!=MAP_FAILED);make_vtables();fixture();
    uint32_t pp=gmalloc(56), result=gmalloc(4);
    P32(pp,960); P32(pp+4,540); P32(result,0xdeadbeef);
    uint32_t args[]={0,0,0,0,0,pp,result};
    assert(invoke(D3D_CreateDevice,args,7)==D3DERR_NOTAVAILABLE);
    assert(!G32(result) && !the_device && !d3d_surf_live);
    backend_ready=1;
    assert(invoke(D3D_CreateDevice,args,7)==D3D_OK && G32(result));
    puts("PASS: device failure and retry without orphaned backbuffer");
    // Failed eviction must leave the live guest copy readable, and the next
    // attempt must be able to allocate or reuse an uncorrupted table slot.
    uint32_t surf = new_surface(0,128,128,21,0,0,0,0,0,0);
    uint32_t data = surf_pin(surf);
    MEM[data]=0x5a;
    fail_growth=1; surf_unpin(surf); fail_growth=0;
    assert(!ev_count && !ev_cap && G32(OBJ_F(surf,S_DATA))==data);
    assert(surf_pin(surf)==data);
    fail_copy=1; surf_unpin(surf); fail_copy=0;
    assert(!ev_count && !ev_cap && surf_pin(surf)==data);
    surf_unpin(surf);
    assert(ev_count==1 && MEM[surf_pin(surf)]==0x5a);
    uint32_t slot=ev_free_head;
    fail_copy=1; surf_unpin(surf); fail_copy=0;
    assert(slot && slot==ev_free_head && !ev_count);
    assert(MEM[surf_pin(surf)]==0x5a); surf_unpin(surf);
    release(surf); g_d3d.frames+=4; reap();
    assert(!ev_count);
    puts("PASS: failed eviction preserves data and slots, including retry");
    for(unsigned i=0;i<2000;i++){
        uint32_t t=load();validate(t);invoke(Unk_Release,(uint32_t[]){t},1);g_d3d.frames+=4;reap();g_d3d.frames+=4;reap();
        if(i%250==0)printf("DDS reuse iteration %u\n",i);
    }
    printf("PASS: 2000 actual DDS loads, all mip bytes, eviction/restore, release and heap reuse\n");
    return 0;
}
