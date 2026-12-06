/* Independently authored synthetic guest test; no original game code. */
#include "rt.h"
#include "rt_table.h"
#include "ios_host.h"
static void fixture_add(CPU *c) { RETC(ARG(0) + ARG(1)); }
const FnEntry g_fn_table_exe[]={{0x00401000u,fixture_add}};
const unsigned g_fn_count_exe=1;
const FnEntry g_fn_table_d3dx9[]={{0,0}},g_fn_table_bink[]={{0,0}},g_fn_table_x3da[]={{0,0}};
const unsigned g_fn_count_d3dx9=0,g_fn_count_bink=0,g_fn_count_x3da=0;
static CPU *fixture_cpu;
int ios_fixture_init(void) {
    MEM=ios_guest_reserve();
    if(!MEM)return 0;
    rt_init_shims();
    CPU *c=rt_new_cpu();
    if(!c)return 0;
    rt_thread_init(c);
    fixture_cpu=c;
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


#ifdef IOS_REGISTRY_FIXTURE
#include <string.h>
/* Never load a PE image or game files here. Resolve registrations without
 * invoking unknown signatures; only explicitly tested benign APIs are called. */
static int registry_row(const char *dll,const char *name,const char *kind,void *context) {
    FILE *out=context;
    if(strpbrk(dll,"\t\r\n")||strpbrk(name,"\t\r\n"))return 0;
    if(!rt_import_opt(dll,name))return 0;
    return fprintf(out,"%s\t%s\t%s\n",dll,name,kind)>0;
}
int ios_registry_fixture(const char *directory) {
    if(!ios_fixture_init())return 0;
    CPU *c=fixture_cpu;
    uint32_t esp=c->r[4];
    uint32_t qpf=rt_import_opt("kernel32.dll","QueryPerformanceFrequency");
    uint32_t qpc=rt_import_opt("KERNEL32.DLL","QueryPerformanceCounter");
    uint32_t heap=rt_import_opt("kernel32.dll","GetProcessHeap");
    uint32_t alloc=rt_import_opt("kernel32.dll","HeapAlloc");
    uint32_t release=rt_import_opt("kernel32.dll","HeapFree");
    if(!qpf||!qpc||!heap||!alloc||!release)return 0;
    if(rt_import_opt("KERNEL32.DLL","QueryPerformanceFrequency")!=qpf)return 0;
    if(rt_import_opt("fixture-missing.dll","Missing"))return 0;
    uint32_t buf=gmalloc(16);
    if(!buf)return 0;
    if(rt_invoke(c,qpf,1,&buf)!=1||!M32(buf)||c->r[4]!=esp)return 0;
    if(rt_invoke(c,qpc,1,&buf)!=1||c->r[4]!=esp)return 0;
    uint64_t before=(uint64_t)M32(buf)|((uint64_t)M32(buf+4)<<32);
    if(rt_invoke(c,qpc,1,&buf)!=1||c->r[4]!=esp)return 0;
    uint64_t after=(uint64_t)M32(buf)|((uint64_t)M32(buf+4)<<32);
    gfree(buf);
    if(after<before)return 0;
    uint32_t h=rt_invoke(c,heap,0,NULL);
    if(!h||c->r[4]!=esp)return 0;
    uint32_t args[]={h,8,64};
    uint32_t p=rt_invoke(c,alloc,3,args);
    if(!p||c->r[4]!=esp)return 0;
    for(unsigned i=0;i<64;i++)if(MEM[p+i])return 0;
    M32(p)=0x10203040u;
    if(M32(p)!=0x10203040u)return 0;
    args[1]=0;args[2]=p;
    if(rt_invoke(c,release,3,args)!=1||c->r[4]!=esp)return 0;
    if(!rt_import_opt("xinput1_3.dll","#2") ||
       !rt_import_opt("msvcrt.dll","_iob"))return 0;
    char path[1200],tmp[1200];
    int a=snprintf(path,sizeof path,"%s/registry.tsv",directory);
    int b=snprintf(tmp,sizeof tmp,"%s/registry.tmp",directory);
    if(a<0||b<0||(size_t)a>=sizeof path||(size_t)b>=sizeof tmp)return 0;
    FILE *out=fopen(tmp,"w");
    if(!out)return 0;
    int ok=fputs("# ios-runtime-registry-v1\n",out)>=0;
    if(ok)ok=rt_visit_registered_imports(registry_row,out);
    if(ok)ok=fputs("# complete\n",out)>=0;
    if(fclose(out))ok=0;
    if(!ok||rename(tmp,path))return 0;
    puts("PASS: real registry resolution and representative clock/heap ABI");
    return 1;
}
#endif
