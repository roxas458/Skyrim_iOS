/* Independently authored synthetic guest test; no original game code. */
#include "rt.h"
#include "rt_table.h"
#include "ios_host.h"
static void fixture_add(CPU *c) { RETC(ARG(0) + ARG(1)); }
const FnEntry g_fn_table_exe[]={{0x00401000u,fixture_add}};
const unsigned g_fn_count_exe=1;
const FnEntry g_fn_table_d3dx9[]={{0,0}},g_fn_table_bink[]={{0,0}},g_fn_table_x3da[]={{0,0}};
const unsigned g_fn_count_d3dx9=0,g_fn_count_bink=0,g_fn_count_x3da=0;
int ios_fixture_init(void) {
    MEM=ios_guest_reserve();
    if(!MEM)return 0;
    rt_init_shims();
    CPU *c=rt_new_cpu();
    if(!c)return 0;
    rt_thread_init(c);
    const uint32_t args[]={19,23};
    uint32_t esp=c->r[4];
    if(rt_invoke(c,0x00401000u,2,args)!=42||c->r[4]!=esp)return 0;
    uint32_t p=gmalloc(64);
    if(!p)return 0;
    M32(p)=0x10203040u;
    int ok=M32(p)==0x10203040u;
    gfree(p);
    return ok;
}
