// M2 host: loads a 32-bit PE image into the guest address space, binds its imports to native
// shims, builds the main thread (stack + TEB) and runs the recompiled entry point.
//
//   fnvhost <game.exe> [args...]
//
// An import with no shim stops the run and names itself â€” that list is the M2 work queue.
#include <execinfo.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "FNVGuestMemory.h"
#include <pthread.h>
#ifdef __APPLE__
#include <pthread/qos.h>
#endif
#include "../rt.h"
#include "host.h"
#include "input.h"
int host_run_guest(CPU *c, uint32_t entry);

uint8_t *MEM;
int64_t rt_budget = INT64_MAX;
static _Thread_local jmp_buf *trap_jb;
static _Thread_local int trap_code;
static _Thread_local uint32_t trap_addr;
static _Thread_local CPU *import_cpu;
void host_heap_fault(const char *why,uint32_t address,uint32_t expected,uint32_t actual){
    (void)why;(void)expected;(void)actual;
    CPU *c=import_cpu;
    if(c){
        uint32_t esp=REG(c,R_ESP);
        fprintf(stderr,"[heap-context] guest=%#x eip=%#x caller=%#x eax=%#x ecx=%#x edx=%#x edi=%#x\n",address,REG(c,644),esp<=0xfffffffbu?G32(esp):0,REG(c,R_EAX),REG(c,R_ECX),REG(c,R_EDX),REG(c,28));
        if(esp<=0xffffff00u){fprintf(stderr,"[heap-stack] esp=%#x",esp);for(int i=0;i<40;i++)fprintf(stderr," %#x",G32(esp+4u*i));fprintf(stderr,"\n");}
    }
    void *frames[24]; int n = backtrace(frames, 24);
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
}

void rt_trap(CPU *c, int code, uint32_t addr) {
    (void)c;
    trap_code = code;
    trap_addr = addr;
    longjmp(*trap_jb, 1);
}

static const char *trap_name(int code) {
    switch (code) {
    case TRAP_BUDGET: return "budget";
    case TRAP_BRANCHIND: return "unresolved indirect branch";
    case TRAP_DIV0: return "divide by zero";
    case TRAP_FALLOUT: return "fell out of function";
    case TRAP_UNSUPPORTED: return "unsupported/not emitted";
    case TRAP_NOFN: return "no function at address";
    case TRAP_INT3: return "int3";
    case TRAP_IMPORT: return "unimplemented import";
    default: return "?";
    }
}

static uint32_t rd32(uint32_t a) { uint32_t v; memcpy(&v, MEM + a, 4); return v; }

// ---- imports ---------------------------------------------------------------------------------
HostImport host_imports[MAX_IMPORTS];
int host_import_count;
void host_sync_boundary(CPU *c);

// Keep all RVA arithmetic inside the validated, mapped image.
static uint32_t image_size, import_rva;
static int image_span(uint32_t offset, uint32_t bytes) {
    return offset <= image_size && bytes <= image_size - offset;
}
static const char *image_string(uint32_t base, uint32_t offset) {
    if (!image_span(offset, 1)) return NULL;
    const char *s = (const char *)MEM + base + offset;
    return memchr(s, 0, image_size - offset) ? s : NULL;
}
static int bind_imports(uint32_t base) {
    if (!import_rva) return 1;
    for (uint32_t d = import_rva; image_span(d, 20); d += 20) {
        uint32_t name = rd32(base + d + 12);
        if (!name) return 1;
        const char *dll = image_string(base, name);
        uint32_t ilt = rd32(base + d), iat = rd32(base + d + 16);
        if (!dll || !iat) return 0;
        if (!ilt) ilt = iat;
        for (;; ilt += 4, iat += 4) {
            if (!image_span(ilt, 4) || !image_span(iat, 4)) return 0;
            uint32_t e = rd32(base + ilt);
            if (!e) break;
            if (host_import_count >= MAX_IMPORTS) return 0;
            HostImport *hi = &host_imports[host_import_count];
            snprintf(hi->dll, sizeof hi->dll, "%s", dll);
            if (e & 0x80000000u) snprintf(hi->name, sizeof hi->name, "#%u", e & 0xFFFF);
            else {
                const char *symbol = image_string(base, e + 2);
                if (!symbol) return 0;
                snprintf(hi->name, sizeof hi->name, "%s", symbol);
            }
            hi->fn = host_find_shim(hi->dll, hi->name);
            uint32_t thunk = IMPORT_THUNK_BASE + 4 * host_import_count;
            memcpy(MEM + base + iat, &thunk, 4);
            host_import_count++;
        }
    }
    return 0;
}

// The translator emitted a native atomic in place of the call at each of these IAT slots
// (rt.h rt_il, emit.py emit_il). It read the import directory itself to decide that; this is the
// one check that its reading agrees with bind_imports' above. A disagreement would mean inlined
// code performing the wrong atomic -- silently, and only on some machines' timing -- so it ends
// the run rather than warning.
extern const RtILSite rt_il_sites[] __attribute__((weak));
extern const int rt_il_site_count __attribute__((weak));
static int verify_il_sites(void) {
    if (!rt_il_sites) return 1;             // a build whose generated code predates the table
    if (!&rt_il_site_count) return 0;
    for (int k = 0; k < rt_il_site_count; k++) {
        if (rt_il_sites[k].slot < host_image_base || !image_span(rt_il_sites[k].slot - host_image_base, 4)) return 0;
        uint32_t thunk = rd32(rt_il_sites[k].slot);
        int i = (int)((thunk - IMPORT_THUNK_BASE) / 4);
        const char *found = thunk >= IMPORT_THUNK_BASE && i < host_import_count ? host_imports[i].name : "nothing";
        if (strcmp(found, rt_il_sites[k].name)) {
            fprintf(stderr, "[host] IAT %#x holds %s, but the translator inlined %s there\n",
                    rt_il_sites[k].slot, found, rt_il_sites[k].name);
            return 0;
        }
    }
    fprintf(stderr, "[host] %d interlocked import(s) inlined as native atomics\n", rt_il_site_count);
    return 1;
}

// called by rt_call for addresses in the thunk range
// Deltas are taken once per frame rather than per call, so the cost on the call itself is a
// single increment.
void host_import_tick(void) {
    static uint64_t previous[MAX_IMPORTS];
    for (int i = 0; i < host_import_count; i++) {
        uint64_t now = host_imports[i].calls;
        host_imports[i].frame_calls = now - previous[i];
        previous[i] = now;
    }
}

int host_import_frame_report(char *out, size_t cap) {
    int top[3] = {-1, -1, -1};
    uint64_t total = 0;
    for (int i = 0; i < host_import_count; i++) {
        uint64_t n = host_imports[i].frame_calls;
        total += n;
        for (int k = 0; k < 3; k++)
            if (top[k] < 0 || n > host_imports[top[k]].frame_calls) {
                for (int j = 2; j > k; j--) top[j] = top[j - 1];
                top[k] = i; break;
            }
    }
    size_t at = 0;
    at += (size_t)snprintf(out + at, at < cap ? cap - at : 0, "%llu", (unsigned long long)total);
    for (int k = 0; k < 3 && at < cap; k++) {
        if (top[k] < 0 || !host_imports[top[k]].frame_calls) break;
        at += (size_t)snprintf(out + at, cap - at, " %s=%llu", host_imports[top[k]].name,
                               (unsigned long long)host_imports[top[k]].frame_calls);
    }
    return (int)at;
}

void rt_import_call(CPU *c, uint32_t addr) {
    int i = (int)((addr - IMPORT_THUNK_BASE) / 4);
    if (i < 0 || i >= host_import_count) rt_trap(c, TRAP_NOFN, addr);
    HostImport *hi = &host_imports[i];
    // Tried and rejected: a fast path here for the Interlocked imports -- by far the most
    // called, nearly five million in one frame during a load -- skipping host_sync_boundary,
    // which a thread spinning on an atomic has nothing to tell anyway. Two runs with it were
    // 23.1 and 22.6 ms a frame against 19.5 and 18.4 without, so it was dropped. The useful
    // lesson is about the measurement, not the patch: run-to-run spread here is about 10% and
    // an hour of building and capturing drifts the machine's thermals further than that, so
    // this harness cannot resolve a few per cent, and A/A/B/B cannot tell an effect from a
    // trend. Interleave, and repeat more, before believing a small number.
    host_sync_boundary(c);
    if (!hi->fn) {
        fprintf(stderr, "[host] unimplemented import %s!%s\n", hi->dll, hi->name);
        rt_trap(c, TRAP_IMPORT, addr);
    }
    static int trace = -1;
    if (trace < 0) trace = getenv("FNV_TRACE") != NULL;
    if (trace) fprintf(stderr, "[imp] %s!%s(%#x, %#x, %#x, %#x)\n", hi->dll, hi->name,
                       G32(REG(c, R_ESP) + 4), G32(REG(c, R_ESP) + 8), G32(REG(c, R_ESP) + 12), G32(REG(c, R_ESP) + 16));
    hi->calls++;                       // diagnostics only: a lost increment costs nothing
    CPU *previous_import=import_cpu;import_cpu=c;
    hi->fn(c);
    import_cpu=previous_import;
    if (trace) fprintf(stderr, "[imp]   -> %#x\n", REG(c, R_EAX));
}

// ---- loader ----------------------------------------------------------------------------------
static uint32_t map_pe(const uint8_t *d, size_t n) {
    // The guest heap starts at 0x40000000. Reject incomplete images before
    // publishing the entry point, even when the file changed after preflight.
    if (n < 64 || memcmp(d, "MZ", 2)) return 0;
    uint32_t pe;
    memcpy(&pe, d + 0x3C, 4);
    if (pe > n - 24 || memcmp(d + pe, "PE\0\0", 4)) return 0;
    uint16_t machine, nsec, osz, magic;
    memcpy(&machine, d + pe + 4, 2);
    memcpy(&nsec, d + pe + 6, 2);
    memcpy(&osz, d + pe + 20, 2);
    size_t sections = (size_t)pe + 24 + osz;
    if (machine != 0x14c || osz < 96 || !nsec || sections + 40u * nsec > n) return 0;
    const uint8_t *opt = d + pe + 24;
    memcpy(&magic, opt, 2);
    if (magic != 0x10b) return 0;
    uint32_t base, soh, ep, directories, tls_rva = 0;
    memcpy(&ep, opt + 16, 4); memcpy(&base, opt + 28, 4);
    memcpy(&image_size, opt + 56, 4); memcpy(&soh, opt + 60, 4);
    memcpy(&directories, opt + 92, 4);
    if (!base || (uint64_t)base + image_size > 0x40000000ull ||
        !ep || ep >= image_size || soh > n || soh > image_size ||
        soh < sections + 40u * nsec || directories > (osz - 96u) / 8u) return 0;
    import_rva = 0;
    if (directories > 1) memcpy(&import_rva, opt + 96 + 8, 4);
    if (directories > 9) memcpy(&tls_rva, opt + 96 + 9 * 8, 4);
    memcpy(MEM + base, d, soh);
    for (int i = 0; i < nsec; i++) {
        const uint8_t *s = d + sections + 40 * i;
        uint32_t vs, va, rs, rp;
        memcpy(&vs, s + 8, 4); memcpy(&va, s + 12, 4);
        memcpy(&rs, s + 16, 4); memcpy(&rp, s + 20, 4);
        uint32_t take = rs < vs || !vs ? rs : vs;
        if (!image_span(va, vs ? vs : rs) || (rs && (rp > n || rs > n - rp))) return 0;
        if (take) memcpy(MEM + base + va, d + rp, take);
    }
    if (tls_rva) {
        if (!image_span(tls_rva, 24)) return 0;
        uint32_t td[5]; memcpy(td, MEM + base + tls_rva, sizeof td);
        if (td[1] < td[0] || (td[1] != td[0] &&
            (td[0] < base || !image_span(td[0] - base, td[1] - td[0]))) ||
            td[2] < base || !image_span(td[2] - base, 4) ||
            (td[3] && (td[3] < base || !image_span(td[3] - base, 4)))) return 0;
        uint32_t length = td[1] - td[0];
        if ((uint64_t)length + td[4] > image_size) return 0;
        uint8_t *snapshot = malloc((size_t)length + 1);
        if (!snapshot) return 0;
        if (length) memcpy(snapshot, MEM + td[0], length);
        host_tls_template = snapshot;
        host_tls_template_size = length;
        host_tls_block_size = length + td[4];
        P32(td[2], 0);
        uint32_t cb = td[3] ? G32(td[3]) : 0;
        fprintf(stderr, "[host] static TLS: %u-byte template + %u zero-fill%s\n", length, td[4],
                cb ? " (TLS callbacks present: NOT run)" : "");
    }
    host_image_base = base;
    return base + ep;
}

static uint32_t load_pe(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "[loader] Cannot open the game executable.\n"); return 0; }
    long n = fseek(f, 0, SEEK_END) == 0 ? ftell(f) : -1;
    if (n <= 0 || n > UINT32_MAX || fseek(f, 0, SEEK_SET) != 0) {
        fclose(f);
        fprintf(stderr, "[loader] Cannot determine executable size.\n");
        return 0;
    }
    uint8_t *d = malloc((size_t)n);
    int complete = d && fread(d, 1, (size_t)n, f) == (size_t)n;
    fclose(f);
    uint32_t entry = complete ? map_pe(d, (size_t)n) : 0;
    free(d);
    if (!entry) fprintf(stderr, "[loader] %s\n", complete ? "Invalid or incomplete 32-bit image." :
                                             "Cannot read the full executable into memory.");
    return entry;
}

uint32_t host_image_base;
uint8_t *host_tls_template;
uint32_t host_tls_template_size, host_tls_block_size;

// Selected generated entry probes are inserted by the diagnostic builder only.
// The register file is read before LOAD_ENTRY; no guest state is changed.
void rt_diag_entry(CPU *c,uint32_t entry) {
    uint32_t sp=REG(c,R_ESP),object=REG(c,4);
    fprintf(stderr,"[entry-state] entry=%#x return_pc=%#x eax=%#x ecx=%#x edx=%#x esp=%#x ebp=%#x arg0=%#x arg1=%#x arg2=%#x\n",
        entry,sp<=0xfffffff0u?G32(sp):0,REG(c,0),object,REG(c,8),sp,REG(c,20),
        sp<=0xfffffff0u?G32(sp+4):0,sp<=0xfffffff0u?G32(sp+8):0,sp<=0xfffffff0u?G32(sp+12):0);
    if(object<=0xfffffff0u)
        fprintf(stderr,"[entry-object] entry=%#x receiver=%#x words=%#x,%#x,%#x,%#x\n",entry,object,G32(object),G32(object+4),G32(object+8),G32(object+12));
}
void rt_diag_return(CPU *c,uint32_t site,uint32_t callee) {
    fprintf(stderr,"[callee-return] site=%#x callee=%#x eax=%#x ecx=%#x esp=%#x ebp=%#x\n",
        site,callee,REG(c,0),REG(c,4),REG(c,16),REG(c,20));
}

static void on_fault(int sig, siginfo_t *si, void *uctx) {
    (void)uctx;
    uintptr_t raw = si ? (uintptr_t)si->si_addr : 0;
    uintptr_t base = (uintptr_t)MEM;
    uint64_t g = (MEM && raw >= base && raw - base < 0x100000000ULL) ? (uint64_t)(raw - base) : UINT64_MAX;
    char buf[192];
    int len = snprintf(buf, sizeof buf, "\n[host] FAULT sig=%d addr=%p guest=%#llx\n",
                       sig, (void *)raw, (unsigned long long)g);
    if (len > 0) write(STDERR_FILENO, buf, (size_t)len);
    void *frames[32];
    int n = backtrace(frames, 32);
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    _exit(128 + sig);
}

static void install_fault_handler(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_fault;
    sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);
}

int fnv_run_game(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s game.exe [args]\n", argv[0]); return 2; }
    install_fault_handler();
    void *p = fnv_reserve_guest();
    if (p == MAP_FAILED) { perror("reserve 4 GiB guest address space"); return 1; }
    MEM = p;
    // the game's main thread runs the frame: keep it on performance cores ahead of the game's workers
    // (a CLI process otherwise starts at default QoS and can land on efficiency cores)
#ifdef __APPLE__
    if (!getenv("FNV_NO_QOS")) pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
    host_init_args(argc - 1, argv + 1);
    uint32_t entry = load_pe(argv[1]);
    if (!entry || !bind_imports(host_image_base) || !verify_il_sites()) {
        if (entry) fprintf(stderr, "[loader] Import table is incomplete or does not match the translation.\n");
        free(host_tls_template);
        host_tls_template = NULL;
        host_tls_template_size = host_tls_block_size = host_image_base = 0;
        host_import_count = 0;
        munmap(MEM, (size_t)1 << 32);
        MEM = NULL;
        return 1;
    }
    // The overlay may already be ticking. Do not expose a mapping while
    // failed validation could still unmap it underneath the main thread.
    input_publish_image(host_image_base, image_size);
    fprintf(stderr, "[host] image @%#x, entry %#x, %d imports (%d shimmed)\n", host_image_base, entry,
            host_import_count, host_shimmed_count());

    static CPU cpu;
    CPU *c = &cpu;
    host_thread_init(c, 1 << 20);
    ST(c->r + 4256, 0x027F, 2);              // FPU control word as the MSVC CRT expects
    // push a return address that ends the run cleanly
    uint32_t esp = (uint32_t)LD(c->r + 16, 4) - 4;
    memcpy(MEM + esp, &(uint32_t){HOST_EXIT_THUNK}, 4);
    ST(c->r + 16, esp, 4);

    int rc = host_run_guest(c, entry);
    if (rc) return 3;
    fprintf(stderr, "[host] entry returned, EAX=%#x\n", (uint32_t)LD(c->r, 4));
    return 0;
}

// Runs guest code on this host thread with a trap guard; returns 0, or the trap code.
int host_run_guest(CPU *c, uint32_t entry) {
    jmp_buf jb;
    jmp_buf *saved = trap_jb;
    CPU *saved_import=import_cpu;
    trap_jb = &jb;
    if (setjmp(jb)) {
        uint32_t trap_sp=REG(c,16);
        fprintf(stderr, "[host] TRAP (thread %u): %s at %#x (EIP~%#x, stack_return=%#x)\n", G32(REG(c, 272) + 0x24),
                trap_name(trap_code), trap_addr, (uint32_t)LD(c->r + 644, 4),trap_sp<=0xfffffffbu?G32(trap_sp):0);
        rt_calltrace_dump();
        fprintf(stderr,"[guest-state] eax=%#x ecx=%#x edx=%#x ebx=%#x esp=%#x ebp=%#x esi=%#x edi=%#x\n",
            REG(c,0),REG(c,4),REG(c,8),REG(c,12),REG(c,16),REG(c,20),REG(c,24),REG(c,28));
        uint32_t sp=REG(c,16), object=REG(c,4);
        if(sp<=0xffffffbfu) {
            fprintf(stderr,"[guest-stack] @%#x",sp);
            for(int i=0;i<16;i++) fprintf(stderr," %#x",G32(sp+4u*i));
            fprintf(stderr,"\n");
        }
        if(object<=0xffffffdfu) {
            fprintf(stderr,"[guest-ecx-object] @%#x",object);
            for(int i=0;i<8;i++) fprintf(stderr," %#x",G32(object+4u*i));
            uint32_t vt=G32(object);
            fprintf(stderr,"\n");
            if(vt && vt<=0xffffffdfu) {
                fprintf(stderr,"[guest-object-vtable] @%#x",vt);
                for(int i=0;i<8;i++) fprintf(stderr," %#x",G32(vt+4u*i));
                fprintf(stderr,"\n");
            }
        }
        // Register-based indirect COM calls often leave ECX holding a thunk. Inspect
        // the actual first stdcall argument, not only the ECX register.
        if(trap_addr==0 && sp<=0xfffffffbu){
            uint32_t o=G32(sp+4);
            if(o && o<=0xffffffbfu){
                fprintf(stderr,"[guest-arg0-object] @%#x",o);
                for(unsigned i=0;i<16;i++)fprintf(stderr," %#x",G32(o+4*i));
                uint32_t vt=G32(o);fprintf(stderr,"\n");
                if(vt && vt<=0xffffff9fu)for(unsigned i=0;i<24;i++){
                    uint32_t target=G32(vt+4*i),slot=(target-IMPORT_THUNK_BASE)/4;
                    fprintf(stderr,"[guest-arg0-vtable] +%#x target=%#x %s\n",4*i,target,target>=IMPORT_THUNK_BASE&&slot<(uint32_t)host_import_count?host_imports[slot].name:"");
                }
            }
        }
        trap_jb = saved;import_cpu=saved_import;
        return trap_code;
    }
    rt_call(c, entry);
    trap_jb = saved;import_cpu=saved_import;
    return 0;
}
