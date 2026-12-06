/* Independent host ABI fixture. No game executable, assets or authentication code. */
#include "rt.h"
#include "rt_table.h"
#include "ios_host.h"
#include <assert.h>
#include <stdarg.h>
#include <string.h>
#include <sys/wait.h>

uint8_t *MEM;
int g_log_level = 0;
extern unsigned rt_module_count(unsigned);
extern const char *rt_thunk_name(uint32_t);
extern void rt_call_ic(CPU *, uint32_t, const FnEntry **);

void rt_fatal(const char *fmt, ...) {
    va_list ap;
    va_start(ap,fmt);
    vfprintf(stderr,fmt,ap);
    va_end(ap);
    fputc('\n',stderr);
    _Exit(73);
}

/* Never initialize production shims in this isolated test. */
#define UNUSED_INIT(name) void name(void) { abort(); }
UNUSED_INIT(k32_init)
UNUSED_INIT(user32_init)
UNUSED_INIT(misc_init)
UNUSED_INIT(input_init)
UNUSED_INIT(d3d9_init)
UNUSED_INIT(dinput_init)
UNUSED_INIT(dsound_init)
UNUSED_INIT(msvcrt_init)
UNUSED_INIT(marvel_shims_init)
UNUSED_INIT(skyrim_shims_init)
UNUSED_INIT(xaudio2_init)
int platform_frame_count(void) { return 0; }
void prof_report(void) {}
void cpu_report(void) {}

static void add(CPU *c) { RETC(ARG(0)+ARG(1)); }
static void sub(CPU *c) { RET(ARG(0)-ARG(1),2); }
static void mul(CPU *c) { RETC(ARG(0)*ARG(1)); }
static void xor_fn(CPU *c) { RET(ARG(0)^ARG(1),2); }
static void host_add(CPU *c) { RET(ARG(0)+7,1); }
const FnEntry g_fn_table_exe[]={{0x00401000u,add}};
const FnEntry g_fn_table_d3dx9[]={{0x08001000u,sub}};
const FnEntry g_fn_table_bink[]={{0x09001000u,mul}};
const FnEntry g_fn_table_x3da[]={{0x0a001000u,xor_fn}};
const unsigned g_fn_count_exe=1,g_fn_count_d3dx9=1,g_fn_count_bink=1,g_fn_count_x3da=1;

static const ShimDef defs[]={{"fixture.dll","AddSeven",host_add},
    {"steam_api.dll","Example",host_add},{NULL,NULL,NULL}};
static int visit_fixture(const char *dll,const char *name,const char *kind,void *context) {
    unsigned *count=context;
    assert(!strcmp(dll,"fixture"));
    assert((!strcmp(name,"AddSeven")&&!strcmp(kind,"function"))||
           (!strcmp(name,"GuestExport")&&!strcmp(kind,"data")));
    (*count)++;
    return 1;
}

static void expect_fatal(CPU *c,uint32_t address) {
    pid_t pid=fork();
    assert(pid>=0);
    if(pid==0) {
        uint32_t arg=1;
        (void)rt_invoke(c,address,1,&arg);
        _Exit(99);
    }
    int status=0;
    assert(waitpid(pid,&status,0)==pid);
    assert(WIFEXITED(status)&&WEXITSTATUS(status)==73);
}

static void expect_auth_rejected(int optional) {
    pid_t pid=fork();
    assert(pid>=0);
    if(pid==0) {
        if(optional) (void)rt_import_opt("STEAM_API.dll","Example");
        else (void)rt_import("steam_api.dll","Example");
        _Exit(99);
    }
    int status=0;
    assert(waitpid(pid,&status,0)==pid);
    assert(WIFEXITED(status)&&WEXITSTATUS(status)==73);
}

int main(void) {
    MEM=ios_guest_reserve();
    assert(MEM);
    CPU cpu={0};
    cpu.r[4]=0x10400000u;
    cpu.fs_base=0x18000000u;
    M32(cpu.fs_base+0x24)=1;
    const uint32_t esp=cpu.r[4],args[]={19,3};
    const uint32_t addresses[]={0x00401000u,0x08001000u,0x09001000u,0x0a001000u};
    const uint32_t expected[]={22,16,57,16};
    assert(g_nmodules==4);
    for(unsigned i=0;i<4;i++) {
        assert(rt_module_count(i)==1);
        assert(g_modules[i].table[0].addr==addresses[i]);
        for(unsigned pass=0;pass<64;pass++) {
            assert(rt_invoke(&cpu,addresses[i],2,args)==expected[i]);
            assert(cpu.r[4]==esp);
        }
    }
    assert(rt_module_count(4)==0);
    puts("PASS: four module tables and 256 calls; cdecl/stdcall stack restoration");

    const FnEntry *cache=NULL;
    cpu.r[4]=esp-12;
    M32(cpu.r[4])=0xfeedf00d;
    M32(cpu.r[4]+4)=args[0];
    M32(cpu.r[4]+8)=args[1];
    rt_call_ic(&cpu,addresses[0],&cache);
    assert(cpu.r[0]==22&&cache==&g_fn_table_exe[0]&&cpu.r[4]==esp-8);
    cpu.r[4]=esp;
    puts("PASS: indirect-call cache");

    rt_register_shims(defs);
    uint32_t thunk=rt_import("fixture.dll","AddSeven");
    assert(thunk>=GUEST_THUNK_BASE);
    assert(rt_import("FIXTURE.DLL","AddSeven")==thunk);
    assert(rt_import_opt("fixture.dll","AddSeven")==thunk);
    assert(rt_thunk_name(thunk)!=NULL);
    assert(rt_invoke(&cpu,thunk,1,args)==26&&cpu.r[4]==esp);
    puts("PASS: registered import resolves, caches and calls host function");

    rt_register_data("fixture.dll","GuestExport",addresses[2]);
    assert(rt_import_opt("fixture.dll","GuestExport")==addresses[2]);
    assert(rt_import("fixture.dll","GuestExport")==addresses[2]);
    assert(rt_invoke(&cpu,addresses[2],2,args)==57);
    puts("PASS: guest export resolution");
    unsigned visited=0;
    assert(rt_visit_registered_imports(visit_fixture,&visited)&&visited==2);
    puts("PASS: registration visitor lists function/data and excludes authentication");

    assert(rt_import_opt("fixture.dll","Missing")==0);
    expect_fatal(&cpu,rt_import("fixture.dll","Missing"));
    /* Unknown call logs arguments; keep all synthetic stack words initialized. */
    M32(esp)=0; M32(esp+4)=0; M32(esp+8)=0;
    expect_fatal(&cpu,0x00402000u);
    puts("PASS: unknown optional import returns zero; unresolved required calls fail");
    expect_auth_rejected(0);
    expect_auth_rejected(1);
    puts("PASS: missing iOS authentication backend fails closed");
    assert(ios_guest_release(MEM)==0);
    puts("PASS: isolated host runtime ABI (no PE load, game or device execution)");
    return 0;
}
