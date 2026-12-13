// Handles, threads and synchronisation: events, semaphores, mutexes, critical sections, waits.
// Each guest thread is a host pthread running recompiled code on its own CPU + stack + TEB.
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <TargetConditionals.h>
#endif
#include "shims.h"
#include "critical_section_cache.h"

// ---- handle table ----------------------------------------------------------------------------
#define MAXH 65536
static struct { int type; void *obj; } htab[MAXH];
static pthread_mutex_t hlock = PTHREAD_MUTEX_INITIALIZER;
// All slots below this hint are occupied. Closing a slot lowers it as needed.
// Allocation still returns the lowest free handle, exactly as the old scan did.
static uint32_t handle_first_free = 64;
uint32_t handle_new(int type, void *obj) {
    pthread_mutex_lock(&hlock);
    for (uint32_t i = handle_first_free; i < MAXH; i++) {
        if (!htab[i].type) {
            htab[i].type = type; htab[i].obj = obj;
            handle_first_free = i + 1;
            pthread_mutex_unlock(&hlock);
            return i * 4;
        }
    }
    handle_first_free = MAXH;
    pthread_mutex_unlock(&hlock);
    return 0;
}
void *handle_get(uint32_t h, int type) {
    uint32_t i = h / 4;
    pthread_mutex_lock(&hlock);
    void *obj = i < MAXH && htab[i].type == type ? htab[i].obj : NULL;
    pthread_mutex_unlock(&hlock);
    return obj;
}
int handle_type(uint32_t h) {
    uint32_t i = h / 4;
    pthread_mutex_lock(&hlock);
    int type = i < MAXH ? htab[i].type : 0;
    pthread_mutex_unlock(&hlock);
    return type;
}
void file_close_obj(void *obj) __attribute__((weak));
void file_close_obj(void *obj) { (void)obj; }

static void *handle_detach(uint32_t h, int *type_out) {
    uint32_t i = h / 4;
    void *obj = NULL;
    int type = 0;
    pthread_mutex_lock(&hlock);
    if (i < MAXH && htab[i].type) {
        type = htab[i].type;
        obj = htab[i].obj;
        htab[i].type = 0;
        htab[i].obj = NULL;
        if (i >= 64 && i < handle_first_free) handle_first_free = i;
    }
    pthread_mutex_unlock(&hlock);
    if (type_out) *type_out = type;
    return obj;
}

void handle_close(uint32_t h) {
    int type = 0;
    void *obj = handle_detach(h, &type);
    if (type == H_FILE) file_close_obj(obj);
}

// ---- waitable objects ------------------------------------------------------------------------
typedef struct {
    pthread_mutex_t m; pthread_cond_t cv;
    int manual, signaled;          // event
    int count, max;                // semaphore
    pthread_t owner; int recursion; int owned;  // mutex
    int done; uint32_t exit_code;  // thread
    int suspend;                   // thread: >0 while suspended (CREATE_SUSPENDED / SuspendThread)
    // Who produces what a frame is waiting for. A frame that spends its time blocked on one
    // event says which event in the report; these say who created it and who last signalled it,
    // which is the other half of the question and the only part that names guest code.
    uint32_t created_by, signals, last_set_by;
} Obj;

// ---- where a blocked thread is blocked -------------------------------------------------------
// The frame report can say that the presenting thread spent its frame waiting rather than
// running, and could not say what it was waiting in. This is that, and it is always on: each
// thread accumulates its own time inside the four calls that can block, and leaves a word saying
// what it is inside right now. Every slot belongs to one thread and is written only by it, so
// there is no lock on the path; a reader can see a torn snapshot, which for a diagnostic is a
// fair price for costing the blocked thread nothing.
// ReadFile is the fifth, and until now it was the one nobody counted: a thread inside read() is
// off the processor exactly like a thread inside a wait, but it appeared in no total, so a frame
// that spent its time in the file system read as a frame that spent its time nowhere. The
// first-sight hitch has that shape -- 342 ms of wall time against 131.7 ms of CPU across every
// thread in the process -- which is what this is here to confirm or rule out.
enum { WK_CS, WK_WAIT1, WK_WAITN, WK_SLEEP, WK_IO, WK_COUNT };
static const char *wk_name[WK_COUNT] = { "EnterCriticalSection", "WaitForSingleObject",
                                         "WaitForMultipleObjects", "Sleep", "ReadFile" };
typedef struct {
    uint64_t ns[WK_COUNT], longest[WK_COUNT];
    uint32_t calls[WK_COUNT], longest_obj[WK_COUNT];
    uint32_t tid, in_object; const char *in_what;   // what this thread is inside at this moment
    uint64_t entered;
    uint32_t spin0;                                 // Sleep(0) calls: counted, never timed
} WaitStat;
static WaitStat wait_slots[64];
static unsigned wait_slot_count;
static _Thread_local WaitStat *my_wait;
static _Thread_local uint32_t wait_hot_object;   // what this thread waited longest on, last report
static WaitStat *wait_mine(void) {
    if (!my_wait) {
        unsigned i = __atomic_fetch_add(&wait_slot_count, 1, __ATOMIC_RELAXED);
        my_wait = &wait_slots[i < 64 ? i : 63];
        my_wait->tid = (uint32_t)(uintptr_t)pthread_self();
    }
    return my_wait;
}
// Only calls that can actually block are timed. The game spins with Sleep(0) and zero-timeout
// waits tens of thousands of times a frame, and two clock reads on each of those cost more than
// everything being measured -- a first version of this accounting took about 40% of the frame.
// Bracket a call that can block: host_wait_in() before it, host_wait_out() after.
static uint64_t host_wait_in(int kind, uint32_t object) {
    WaitStat *w = wait_mine();
    w->in_what = wk_name[kind]; w->in_object = object;
    return w->entered = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}
static void host_wait_out(int kind, uint32_t object, uint64_t t0) {
    WaitStat *w = wait_mine();
    uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;
    w->ns[kind] += dt; w->calls[kind]++;
    if (dt > w->longest[kind]) { w->longest[kind] = dt; w->longest_obj[kind] = object; }
    w->in_what = NULL; w->in_object = 0;
}

// Windows' Sleep(0) gives up the rest of the thread's quantum to another runnable thread of the
// same priority; it is what a spin loop is built on, and the game spins on it tens of thousands
// of times a frame. usleep(0) on Darwin returns without going near the scheduler, so until now
// that loop was a bare spin: a thread holding a core and declining to pass it to the one thread
// everyone in the frame is waiting for. sched_yield() is the call that means what Sleep(0) means.
//
// MEASURED, AND IT IS THE WRONG TRADE. On the device, with the loading probe: yielding gave a
// median frame of 31.58 ms against 23.51 ms spinning -- 31.7 fps against 42.5 -- and nearly
// doubled the presenting thread's own CPU per frame, 17.66 ms against 9.96. The reason is the
// call count. This loop runs at about 2.8 million Sleep(0) calls a second on one thread, so a
// system call per iteration is not a yield, it is a tax on the hottest loop in the process.
//
// So the default is the bare spin again, and FNV_SLEEP0=yield asks for the other behaviour.
// The semantics are still not Windows', and the gap is still worth something one day -- but a
// yield that costs eleven frames a second is not the way to close it.
//
// The number that came out of counting these is worth more than the fix was: 422 million calls
// in a two-and-a-half minute run, on the thread that presents. Whatever that loop is waiting
// for, it waits by burning a core, and that is its own problem to chase.
static int sleep0_yield = -1;
void host_wait_sleep(uint32_t ms, unsigned us) {   // Sleep() lives in shims_kernel32.c
    if (!ms) {
        wait_mine()->spin0++;
        if (sleep0_yield < 0) { const char *e = getenv("FNV_SLEEP0"); sleep0_yield = e && !strcmp(e, "yield"); }
        if (sleep0_yield) sched_yield();
        return;
    }
    uint64_t t0 = host_wait_in(WK_SLEEP, ms);
    usleep(us);
    host_wait_out(WK_SLEEP, ms, t0);
}

// Bracket a file read, from shims_files.c. The byte count stands in for the object, so the
// report's "longest" says how big the slowest read was.
// Per thread, so the snapshot can name which thread is inside a read; and across the whole
// process, because the thread that reads is not the thread that presents, and the question the
// frame report has to answer is where a frame's missing milliseconds went -- in any thread.
static uint64_t io_ns, io_bytes; static uint32_t io_calls;
uint64_t host_io_in(uint32_t bytes);
uint64_t host_io_in(uint32_t bytes) { return host_wait_in(WK_IO, bytes); }
void host_io_out(uint32_t bytes, uint64_t t0);
void host_io_out(uint32_t bytes, uint64_t t0) {
    host_wait_out(WK_IO, bytes, t0);
    __atomic_fetch_add(&io_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, __ATOMIC_RELAXED);
    __atomic_fetch_add(&io_bytes, bytes, __ATOMIC_RELAXED);
    __atomic_fetch_add(&io_calls, 1u, __ATOMIC_RELAXED);
}
// What is on the other end of the object a frame spent its time waiting on.
int host_event_info(uint32_t handle, char *out, size_t cap);
int host_event_info(uint32_t handle, char *out, size_t cap) {
    Obj *o = handle_get(handle, H_EVENT);
    if (!o || !cap) return 0;
    return snprintf(out, cap, "%#x: created by guest %#x, signalled %u time(s), last from guest %#x",
                    handle, o->created_by, o->signals, o->last_set_by);
}

void host_io_totals(uint64_t *ns, uint64_t *bytes, uint32_t *calls);
void host_io_totals(uint64_t *ns, uint64_t *bytes, uint32_t *calls) {
    if (ns) *ns = __atomic_load_n(&io_ns, __ATOMIC_RELAXED);
    if (bytes) *bytes = __atomic_load_n(&io_bytes, __ATOMIC_RELAXED);
    if (calls) *calls = __atomic_load_n(&io_calls, __ATOMIC_RELAXED);
}

// What the calling thread waited in since the last call: deltas, so a frame reads as a frame.
int host_wait_report(char *out, size_t cap) {
    WaitStat *w = wait_mine();
    static _Thread_local uint64_t prev_ns[WK_COUNT]; static _Thread_local uint32_t prev_calls[WK_COUNT];
    size_t at = 0;
    for (int k = 0; k < WK_COUNT; k++) {
        uint64_t ns = w->ns[k] - prev_ns[k];
        uint32_t n = w->calls[k] - prev_calls[k];
        prev_ns[k] = w->ns[k]; prev_calls[k] = w->calls[k];
        if (!n || at >= cap) continue;
        at += (size_t)snprintf(out + at, cap - at, "%s%s %.1f ms over %u call(s)",
                               at ? ", " : "", wk_name[k], ns / 1e6, n);
        if (w->longest_obj[k] && at < cap)
            at += (size_t)snprintf(out + at, cap - at, " (longest %.1f on %#x)",
                                   w->longest[k] / 1e6, w->longest_obj[k]);
        if (k == WK_WAIT1) wait_hot_object = w->longest_obj[k];
        w->longest[k] = 0; w->longest_obj[k] = 0;
    }
    { static _Thread_local uint32_t prev_spin0;
      uint32_t n = w->spin0 - prev_spin0; prev_spin0 = w->spin0;
      if (n && at < cap) at += (size_t)snprintf(out + at, cap - at, "%sSleep(0) x%u", at ? ", " : "", n); }
    if (wait_hot_object && at < cap) {
        at += (size_t)snprintf(out + at, cap - at, " | event ");
        at += (size_t)host_event_info(wait_hot_object, out + at, cap - at);
    }
    return (int)at;
}

// What every other thread is inside at this moment -- the other end of the wait.
int host_wait_threads(char *out, size_t cap) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    size_t at = 0;
    unsigned n = __atomic_load_n(&wait_slot_count, __ATOMIC_RELAXED);
    for (unsigned i = 0; i < n && i < 64 && at < cap; i++) {
        WaitStat *w = &wait_slots[i];
        const char *what = w->in_what;              // may go NULL under us: a diagnostic, not a lock
        if (!what) continue;
        at += (size_t)snprintf(out + at, cap - at, "%sthread %x in %s", at ? ", " : "", w->tid, what);
        if (w->in_object && at < cap) at += (size_t)snprintf(out + at, cap - at, " %#x", w->in_object);
        if (at < cap && now > w->entered)
            at += (size_t)snprintf(out + at, cap - at, " for %.0f ms", (now - w->entered) / 1e6);
    }
    return (int)at;
}

// Snapshots are written by the owning thread at shim boundaries. Never sample another
// thread's live CPU/register file or unsynchronised RT_CALLTRACE ring.
typedef struct { uint32_t tid, caller, object, trace[8]; uint64_t transitions; const char *state; } SyncDiag;
static SyncDiag diagnostics[64];
static unsigned diagnostic_count;
static pthread_mutex_t diagnostic_lock = PTHREAD_MUTEX_INITIALIZER;
static _Thread_local SyncDiag *my_diagnostic;
static _Thread_local unsigned diagnostic_calls;
static int diagnostic_enabled(void) { return getenv("FNV_TRACE_SYNC") != NULL; }
static void diagnostic_state(CPU *c, const char *state, uint32_t object) {
    if (!diagnostic_enabled()) return;
    pthread_mutex_lock(&diagnostic_lock);
    if (!my_diagnostic && diagnostic_count < 64) {
        my_diagnostic = &diagnostics[diagnostic_count++];
        my_diagnostic->tid = G32(REG(c,272) + 0x24);
    }
    if (my_diagnostic) {
        my_diagnostic->state=state; my_diagnostic->object=object;
        uint32_t sp=REG(c,R_ESP);
        my_diagnostic->caller=sp<=0xfffffffbu?G32(sp):0;
        my_diagnostic->transitions++;
#ifdef RT_CALLTRACE
        for(unsigned i=0;i<8;i++) my_diagnostic->trace[i]=rt_ct_pos>i?rt_ct_ring[(rt_ct_pos-1-i)&255]:0;
#endif
    }
    pthread_mutex_unlock(&diagnostic_lock);
}
void host_sync_boundary(CPU *c) {
    if (!(++diagnostic_calls & 8191)) diagnostic_state(c,"api-progress",0);
}
void host_sync_diagnostics(CPU *c) {
    static uint64_t last;
    if (!diagnostic_enabled()) return;
    uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now-last < 10000000000ull) return;
    last=now;
    diagnostic_state(c,"present",0);
    pthread_mutex_lock(&diagnostic_lock);
    for(unsigned i=0;i<diagnostic_count;i++) {
        SyncDiag *d=&diagnostics[i];
        fprintf(stderr,"[sync-snapshot] tid=%u state=%s object=%#x caller=%#x transitions=%llu recent_entries=",
            d->tid,d->state,d->object,d->caller,(unsigned long long)d->transitions);
        for(unsigned j=0;j<8;j++)fprintf(stderr,"%#x%s",d->trace[j],j==7?"\n":",");
    }
    pthread_mutex_unlock(&diagnostic_lock);
    rt_calltrace_dump();
}

static Obj *obj_new(void) {
    Obj *o = calloc(1, sizeof *o);
    pthread_mutex_init(&o->m, NULL);
    pthread_cond_init(&o->cv, NULL);
    return o;
}

// is the object signaled for the calling thread? (called with o->m held); consumes if it can
static int try_acquire(int type, Obj *o) {
    switch (type) {
    case H_EVENT: if (o->signaled) { if (!o->manual) o->signaled = 0; return 1; } return 0;
    case H_SEMA: if (o->count > 0) { o->count--; return 1; } return 0;
    case H_MUTEX:
        if (!o->owned || pthread_equal(o->owner, pthread_self())) { o->owned = 1; o->owner = pthread_self(); o->recursion++; return 1; }
        return 0;
    case H_THREAD: return o->done;
    }
    return 0;
}

static int can_acquire(int type, Obj *o) {
    switch(type) {
    case H_EVENT: return o->signaled;
    case H_SEMA: return o->count>0;
    case H_MUTEX: return !o->owned || pthread_equal(o->owner,pthread_self());
    case H_THREAD: return o->done;
    default: return 0;
    }
}

static void deadline(struct timespec *ts, uint32_t ms) {
    clock_gettime(CLOCK_REALTIME, ts);
    ts->tv_sec += ms / 1000;
    ts->tv_nsec += (long)(ms % 1000) * 1000000L;
    if (ts->tv_nsec >= 1000000000L) { ts->tv_sec++; ts->tv_nsec -= 1000000000L; }
}

// 0 = WAIT_OBJECT_0, 0x102 = WAIT_TIMEOUT
static uint32_t wait_one(uint32_t h, uint32_t ms) {
    int t = handle_type(h);
    Obj *o = t>=H_EVENT && t<=H_THREAD ? handle_get(h, t) : NULL;
    if (!o) { SETERR(6); return 0xFFFFFFFFu; }
    struct timespec ts; deadline(&ts, ms);
    pthread_mutex_lock(&o->m);
    while (!try_acquire(t, o)) {
        if (ms == 0) { pthread_mutex_unlock(&o->m); return 0x102; }
        int r = ms == 0xFFFFFFFFu ? pthread_cond_wait(&o->cv, &o->m) : pthread_cond_timedwait(&o->cv, &o->m, &ts);
        if (r == ETIMEDOUT) { pthread_mutex_unlock(&o->m); return 0x102; }
    }
    pthread_mutex_unlock(&o->m);
    return 0;
}

// ---- named events / mutexes & thread-local I/O APC queue -------------------------------------
#define MAX_NAMED 128
static struct { int type; char name[128]; uint32_t handle; } named_objs[MAX_NAMED];
static int n_named;
static pthread_mutex_t named_lk = PTHREAD_MUTEX_INITIALIZER;

static uint32_t find_named(int type, const char *name) {
    if (!name || !name[0]) return 0;
    pthread_mutex_lock(&named_lk);
    uint32_t r = 0;
    for (int i = 0; i < n_named; i++)
        if (named_objs[i].type == type && !strcasecmp(named_objs[i].name, name)) { r = named_objs[i].handle; break; }
    pthread_mutex_unlock(&named_lk);
    return r;
}
static void register_named(int type, const char *name, uint32_t handle) {
    if (!name || !name[0]) return;
    pthread_mutex_lock(&named_lk);
    if (n_named < MAX_NAMED) {
        named_objs[n_named].type = type;
        snprintf(named_objs[n_named].name, sizeof named_objs[n_named].name, "%s", name);
        named_objs[n_named].handle = handle;
        n_named++;
    }
    pthread_mutex_unlock(&named_lk);
}

#define MAX_APCS 64
typedef struct { uint32_t fn, err, nbytes, ov; } ApcItem;
static _Thread_local ApcItem apc_q[MAX_APCS];
static _Thread_local int apc_h, apc_t;

void host_queue_io_apc(uint32_t fn, uint32_t err, uint32_t nbytes, uint32_t ov) {
    if (!fn) return;
    int next = (apc_t + 1) % MAX_APCS;
    if (next == apc_h) return;
    apc_q[apc_t] = (ApcItem){fn, err, nbytes, ov};
    apc_t = next;
}
static int drain_io_apcs(CPU *c) {
    int ran = 0;
    while (apc_h != apc_t) {
        ApcItem item = apc_q[apc_h];
        apc_h = (apc_h + 1) % MAX_APCS;
        uint32_t esp = REG(c, R_ESP);
        uint32_t sp = esp - 64;
        P32(sp, HOST_EXIT_THUNK);
        P32(sp + 4, item.err);
        P32(sp + 8, item.nbytes);
        P32(sp + 12, item.ov);
        SETREG(c, R_ESP, sp);
        rt_call(c, item.fn);
        SETREG(c, R_ESP, esp);
        ran++;
    }
    return ran;
}

SHIM(CreateEventA) {
    const char *nm = GSTR(ARG(c, 3));
    uint32_t ex = find_named(H_EVENT, nm);
    if (ex) { SETERR(183 /* ERROR_ALREADY_EXISTS */); RET(c, ex, 4); return; }
    Obj *o = obj_new(); o->manual = (int)ARG(c, 1); o->signaled = (int)ARG(c, 2);
    o->created_by = G32(REG(c, R_ESP));
    uint32_t h = handle_new(H_EVENT, o);
    register_named(H_EVENT, nm, h);
    // One line per event, and the game makes few of them. Without it an object in the frame
    // report is a bare number with nothing on the other end of it.
    fprintf(stderr, "[event] %#x created by guest %#x%s%s\n", h, o->created_by,
            nm && nm[0] ? " name " : "", nm && nm[0] ? nm : "");
    SETERR(0);
    RET(c, h, 4);
}
SHIM(OpenEventA) {
    uint32_t h = find_named(H_EVENT, GSTR(ARG(c, 2)));
    if (!h) SETERR(2);
    RET(c, h, 3);
}
SHIM(SetEvent) {
    Obj *o = handle_get(ARG(c, 0), H_EVENT);
    if (o) {
        uint32_t ra = G32(REG(c, R_ESP));
        pthread_mutex_lock(&o->m);
        o->signaled = 1; o->signals++; o->last_set_by = ra;
        pthread_cond_broadcast(&o->cv); pthread_mutex_unlock(&o->m);
    }
    RET(c, o != NULL, 1);
}
SHIM(ResetEvent) {
    Obj *o = handle_get(ARG(c, 0), H_EVENT);
    if (o) { pthread_mutex_lock(&o->m); o->signaled = 0; pthread_mutex_unlock(&o->m); }
    RET(c, o != NULL, 1);
}
SHIM(CreateSemaphoreA) { Obj *o = obj_new(); o->count = (int)ARG(c, 1); o->max = (int)ARG(c, 2); RET(c, handle_new(H_SEMA, o), 4); }
SHIM(ReleaseSemaphore) {
    Obj *o = handle_get(ARG(c, 0), H_SEMA); uint32_t prev = ARG(c, 2);
    if (!o) { RET(c, 0, 3); return; }
    pthread_mutex_lock(&o->m);
    if (prev) P32(prev, (uint32_t)o->count);
    o->count += (int)ARG(c, 1);
    pthread_cond_broadcast(&o->cv);
    pthread_mutex_unlock(&o->m);
    RET(c, 1, 3);
}
SHIM(CreateMutexA) {
    const char *nm = GSTR(ARG(c, 2));
    uint32_t ex = find_named(H_MUTEX, nm);
    if (ex) { SETERR(183 /* ERROR_ALREADY_EXISTS */); RET(c, ex, 3); return; }
    Obj *o = obj_new();
    if (ARG(c, 1)) { o->owned = 1; o->owner = pthread_self(); o->recursion = 1; }
    uint32_t h = handle_new(H_MUTEX, o);
    register_named(H_MUTEX, nm, h);
    SETERR(0);
    RET(c, h, 3);
}
SHIM(OpenMutexA) {
    uint32_t h = find_named(H_MUTEX, GSTR(ARG(c, 2)));
    if (!h) SETERR(2);
    RET(c, h, 3);
}
SHIM(ReleaseMutex) {
    Obj *o = handle_get(ARG(c, 0), H_MUTEX);
    if (!o) { SETERR(6); RET(c, 0, 1); return; }
    pthread_mutex_lock(&o->m);
    if (!o->owned || !pthread_equal(o->owner, pthread_self())) {
        pthread_mutex_unlock(&o->m); SETERR(288); RET(c, 0, 1); return;
    }
    if (--o->recursion <= 0) { o->owned = 0; o->recursion = 0; pthread_cond_broadcast(&o->cv); }
    pthread_mutex_unlock(&o->m);
    RET(c, 1, 1);
}
SHIM(SleepEx) {
    uint32_t ms = ARG(c, 0), alertable = ARG(c, 1);
    if (alertable && drain_io_apcs(c) > 0) { RET(c, 0xC0u /* WAIT_IO_COMPLETION */, 2); return; }
    if (ms && ms != 0xFFFFFFFFu) {
        uint64_t t0 = host_wait_in(WK_SLEEP, ms);
        usleep((useconds_t)ms * 1000u);
        host_wait_out(WK_SLEEP, ms, t0);
    }
    if (alertable && drain_io_apcs(c) > 0) { RET(c, 0xC0u, 2); return; }
    RET(c, 0, 2);
}
SHIM(WaitForSingleObject) {
    uint32_t h=ARG(c,0),ms=ARG(c,1);
    if(!ms) { RET(c,wait_one(h,0),2); return; }      // a zero timeout cannot block: not timed
    diagnostic_state(c,"wait-one",h);
    uint64_t t0 = host_wait_in(WK_WAIT1, h);
    uint32_t result=wait_one(h,ms);
    host_wait_out(WK_WAIT1, h, t0);
    diagnostic_state(c,"wait-returned",h);
    RET(c,result,2);
}
SHIM(WaitForMultipleObjects) {
    uint32_t n = ARG(c, 0), arr = ARG(c, 1), all = ARG(c, 2), ms = ARG(c, 3);
    Obj *objects[64]; int types[64]; unsigned order[64];
    if(!n || n>64 || !arr || arr>0xffffffffu-4*n) { SETERR(87); RET(c,0xffffffffu,4); return; }
    for(unsigned i=0;i<n;i++) {
        uint32_t h=G32(arr+4*i);types[i]=handle_type(h);order[i]=i;
        objects[i]=types[i]>=H_EVENT&&types[i]<=H_THREAD?handle_get(h,types[i]):NULL;
        if(!objects[i]) { SETERR(6); RET(c,0xffffffffu,4); return; }
        for(unsigned j=0;j<i;j++)if(objects[j]==objects[i]) { SETERR(87); RET(c,0xffffffffu,4); return; }
    }
    for(unsigned i=1;i<n;i++)for(unsigned j=i;j>0 && (uintptr_t)objects[order[j]]<(uintptr_t)objects[order[j-1]];j--) {
        unsigned swap=order[j];order[j]=order[j-1];order[j-1]=swap;
    }
    if(ms)diagnostic_state(c,all?"wait-all":"wait-any",arr);
    uint64_t wait_t0 = ms ? host_wait_in(WK_WAITN, arr) : 0;
    struct timespec start; clock_gettime(CLOCK_MONOTONIC, &start);
    for (;;) {      // simple polling implementation: correct, not fast; revisit if it shows up in profiles
        if (all) {
            for(unsigned i=0;i<n;i++)pthread_mutex_lock(&objects[order[i]]->m);
            int ok=1;
            for(unsigned i=0;i<n;i++)if(!can_acquire(types[i],objects[i]))ok=0;
            if(ok)for(unsigned i=0;i<n;i++)try_acquire(types[i],objects[i]);
            for(unsigned i=n;i>0;i--)pthread_mutex_unlock(&objects[order[i-1]]->m);
            if (ok) { if(ms)host_wait_out(WK_WAITN, arr, wait_t0); if(ms)diagnostic_state(c,"wait-returned",arr); RET(c, 0, 4); return; }
        } else {
            for (uint32_t i = 0; i < n; i++) if (wait_one(G32(arr + 4 * i), 0) == 0) { if(ms)host_wait_out(WK_WAITN, arr, wait_t0); if(ms)diagnostic_state(c,"wait-returned",arr); RET(c, i, 4); return; }
        }
        struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
        int64_t ns=(int64_t)(now.tv_sec-start.tv_sec)*1000000000ll+now.tv_nsec-start.tv_nsec;
        if (ms != 0xFFFFFFFFu && ns/1000000 >= ms) { if(ms)host_wait_out(WK_WAITN, arr, wait_t0); if(ms)diagnostic_state(c,"wait-timeout",arr); RET(c, 0x102, 4); return; }
        usleep(200);
    }
}

// ---- critical sections: guest address -> host recursive mutex ---------------------------------
static pthread_mutex_t *cs_get(uint32_t a) { return skyrim_cs_get(a); }
SHIM(InitializeCriticalSection) { memset(MEM + ARG(c, 0), 0, 24); cs_get(ARG(c, 0)); RET(c, 0, 1); }
SHIM(InitializeCriticalSectionAndSpinCount) { memset(MEM + ARG(c, 0), 0, 24); cs_get(ARG(c, 0)); RET(c, 1, 2); }
SHIM(DeleteCriticalSection) { RET(c, 0, 1); }
SHIM(EnterCriticalSection) {
    uint32_t address=ARG(c,0);pthread_mutex_t *mutex=cs_get(address);
    if(pthread_mutex_trylock(mutex)) {        // only the contended path is timed; the other is free
        diagnostic_state(c,"critical-section",address);
        uint64_t t0 = host_wait_in(WK_CS, address);
        pthread_mutex_lock(mutex);
        host_wait_out(WK_CS, address, t0);
        diagnostic_state(c,"critical-acquired",address);
    }
    RET(c,0,1);
}
SHIM(LeaveCriticalSection) { pthread_mutex_unlock(cs_get(ARG(c, 0))); RET(c, 0, 1); }
SHIM(TryEnterCriticalSection) { RET(c, pthread_mutex_trylock(cs_get(ARG(c, 0))) == 0, 1); }

// interlocked: real atomics on guest memory (with mutex fallback for unaligned guest addresses on ARM64)
static pthread_mutex_t unaligned_ilock = PTHREAD_MUTEX_INITIALIZER;
enum { IL_ADD, IL_XCHG, IL_CMPXCHG };
static uint32_t il_unaligned(uint32_t a, int op, uint32_t val, uint32_t exp) {
    pthread_mutex_lock(&unaligned_ilock);
    uint32_t cur = 0, next = val, ret;
    memcpy(&cur, MEM + a, 4);
    if (op == IL_ADD) { next = cur + val; ret = next; }
    else if (op == IL_XCHG) { ret = cur; }
    else { ret = cur; if (cur != exp) next = cur; }
    memcpy(MEM + a, &next, 4);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&unaligned_ilock);
    return ret;
}
SHIM(InterlockedIncrement) {
    uint32_t a = ARG(c, 0);
    RET(c, !(a & 3) ? __atomic_add_fetch((uint32_t *)(MEM + a), 1, __ATOMIC_SEQ_CST)
                    : il_unaligned(a, IL_ADD, 1, 0), 1);
}
SHIM(InterlockedDecrement) {
    uint32_t a = ARG(c, 0);
    RET(c, !(a & 3) ? __atomic_sub_fetch((uint32_t *)(MEM + a), 1, __ATOMIC_SEQ_CST)
                    : il_unaligned(a, IL_ADD, (uint32_t)-1, 0), 1);
}
SHIM(InterlockedExchange) {
    uint32_t a = ARG(c, 0), v = ARG(c, 1);
    RET(c, !(a & 3) ? __atomic_exchange_n((uint32_t *)(MEM + a), v, __ATOMIC_SEQ_CST)
                    : il_unaligned(a, IL_XCHG, v, 0), 2);
}
SHIM(InterlockedExchangeAdd) {
    uint32_t a = ARG(c, 0), v = ARG(c, 1);
    RET(c, !(a & 3) ? __atomic_fetch_add((uint32_t *)(MEM + a), v, __ATOMIC_SEQ_CST)
                    : il_unaligned(a, IL_ADD, v, 0) - v, 2);
}
SHIM(InterlockedCompareExchange) {
    uint32_t a = ARG(c, 0), v = ARG(c, 1), exp = ARG(c, 2);
    if (!(a & 3)) {
        __atomic_compare_exchange_n((uint32_t *)(MEM + a), &exp, v, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    } else {
        exp = il_unaligned(a, IL_CMPXCHG, v, exp);
    }
    RET(c, exp, 3);
}

// ---- threads ---------------------------------------------------------------------------------
typedef struct { uint32_t start, param; Obj *obj; uint32_t tid; CPU *cpu; uint32_t exit_code; } ThreadStart;
static _Thread_local ThreadStart *current_thread;
static uint32_t next_tid = 2;
extern int host_run_guest(CPU *c, uint32_t entry);   // host.c: trap-guarded call

static void thread_finished(void *p) {
    ThreadStart *ts=p;
    pthread_mutex_lock(&ts->obj->m);
    ts->obj->done=1;ts->obj->exit_code=ts->exit_code;
    pthread_cond_broadcast(&ts->obj->cv);
    pthread_mutex_unlock(&ts->obj->m);
    fprintf(stderr,"[thread] completed tid=%u start=%#x exit=%#x\n",ts->tid,ts->start,ts->exit_code);
    if(ts->cpu)diagnostic_state(ts->cpu,"completed",ts->exit_code);
    current_thread=NULL;free(ts->cpu);free(ts);
}
static void *thread_main(void *p) {
    ThreadStart *ts = p;
    current_thread=ts;
    pthread_cleanup_push(thread_finished,ts);
#ifdef __APPLE__
    if (!getenv("FNV_NO_QOS")) pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);   // game workers
#endif
    pthread_mutex_lock(&ts->obj->m);                      // CREATE_SUSPENDED: wait for ResumeThread
    while (ts->obj->suspend > 0) pthread_cond_wait(&ts->obj->cv, &ts->obj->m);
    pthread_mutex_unlock(&ts->obj->m);
    CPU *c = calloc(1, sizeof *c);
    ts->cpu=c;
    host_thread_init(c, 1 << 20);
    P32(REG(c, 272) + 0x24, ts->tid);
    ST(c->r + 4256, 0x027F, 2);
    uint32_t esp = REG(c, R_ESP) - 8;
    P32(esp, HOST_EXIT_THUNK); P32(esp + 4, ts->param);
    SETREG(c, R_ESP, esp);
    diagnostic_state(c,"started",ts->start);
    int result=host_run_guest(c, ts->start);
    ts->exit_code=result?1067:REG(c,R_EAX);
    pthread_cleanup_pop(1);
    return NULL;
}
SHIM(CreateThread) {
    ThreadStart *ts = calloc(1, sizeof *ts);
    ts->start = ARG(c, 2); ts->param = ARG(c, 3); ts->obj = obj_new();
    ts->tid = __atomic_fetch_add(&next_tid, 1, __ATOMIC_SEQ_CST);
    if (ARG(c, 4) & 4) ts->obj->suspend = 1;
    uint32_t h = handle_new(H_THREAD, ts->obj);
    uint32_t tid=ts->tid,start=ts->start,param=ts->param;
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    static const size_t stack_sizes[] = { 4u << 20, 2u << 20, 1u << 20 };
#else
    static const size_t stack_sizes[] = { 8u << 20, 4u << 20, 2u << 20 };
#endif
    pthread_t th;
    int error = EINVAL;
    for (size_t i = 0; i < sizeof(stack_sizes) / sizeof(stack_sizes[0]); i++) {
        pthread_attr_t at;
        pthread_attr_init(&at);
        error = pthread_attr_setstacksize(&at, stack_sizes[i]);
        if (!error) error = pthread_create(&th, &at, thread_main, ts);
        pthread_attr_destroy(&at);
        if (!error || (error != EAGAIN && error != ENOMEM)) break;
    }
    if(error) {
        fprintf(stderr,"[thread] CreateThread FAILED start=%#x pthread_error=%d (%s)\n",start,error,strerror(error));
        handle_close(h);pthread_cond_destroy(&ts->obj->cv);pthread_mutex_destroy(&ts->obj->m);free(ts->obj);free(ts);
        SETERR(error==EINVAL?87:8);RET(c,0,6);return;
    }
    pthread_detach(th);
    if (ARG(c, 5)) P32(ARG(c, 5), tid);
    fprintf(stderr, "[thread] CreateThread start %#x param %#x flags %#x -> handle %#x tid %u\n",start,param,ARG(c,4),h,tid);
    RET(c, h, 6);
}
SHIM(ResumeThread) {
    Obj *o = handle_get(ARG(c, 0), H_THREAD);
    fprintf(stderr, "[thread] ResumeThread(%#x) %s\n", ARG(c, 0), o ? "" : "-> invalid handle");
    if (!o) { RET(c, 0xFFFFFFFFu, 1); return; }
    pthread_mutex_lock(&o->m);
    int prev = o->suspend;
    if (o->suspend > 0) o->suspend--;
    pthread_cond_broadcast(&o->cv);
    pthread_mutex_unlock(&o->m);
    RET(c, (uint32_t)prev, 1);
}
// Suspending a running thread asynchronously is not supported; only the count is tracked.
SHIM(SuspendThread) { Obj *o = handle_get(ARG(c, 0), H_THREAD); RET(c, o ? (uint32_t)o->suspend : 0xFFFFFFFFu, 1); }
SHIM(SetThreadPriority) { RET(c, 1, 2); }
SHIM(SetThreadIdealProcessor) { RET(c, 0, 2); }
SHIM(GetExitCodeThread) {
    Obj *o = handle_get(ARG(c, 0), H_THREAD);
    if (o) P32(ARG(c, 1), o->done ? o->exit_code : 259 /* STILL_ACTIVE */);
    RET(c, o != NULL, 2);
}
SHIM(ExitThread) {
    uint32_t code=ARG(c,0);
    fprintf(stderr,"[host] ExitThread(%u)\n",code);
    if(current_thread)current_thread->exit_code=code;
    pthread_exit(NULL);
}
SHIM(CloseHandle) {
    uint32_t h = ARG(c, 0);
    if (handle_type(h) == H_THREAD) {
        fprintf(stderr, "[thread] CloseHandle(%#x) thread, caller %#x\n", h, G32(REG(c, R_ESP)));
        static int dumped;
        if (!dumped++) {
            uint32_t sp = REG(c, R_ESP);
            fprintf(stderr, "[thread]   stack:");
            for (int i = 0, n = 0; i < 2048 && n < 24; i++) { uint32_t v = G32(sp + 4 * (uint32_t)i); if (v >= 0x401000 && v < 0x1080000) { fprintf(stderr, " %#x", v); n++; } }
            fprintf(stderr, "\n");
        }
    }
    handle_close(h); RET(c, 1, 1);
}

SHIM_TABLE(sync_shims,
    E(CreateEventA) E(OpenEventA) E(SetEvent) E(ResetEvent) E(CreateSemaphoreA) E(ReleaseSemaphore)
    E(CreateMutexA) E(OpenMutexA) E(ReleaseMutex) E(SleepEx)
    E(WaitForSingleObject) E(WaitForMultipleObjects) E(InitializeCriticalSection)
    E(InitializeCriticalSectionAndSpinCount) E(DeleteCriticalSection) E(EnterCriticalSection)
    E(LeaveCriticalSection) E(TryEnterCriticalSection) E(InterlockedIncrement) E(InterlockedDecrement)
    E(InterlockedExchange) E(InterlockedExchangeAdd) E(InterlockedCompareExchange) E(CreateThread)
    E(ResumeThread) E(SuspendThread) E(SetThreadPriority) E(SetThreadIdealProcessor) E(GetExitCodeThread)
    E(ExitThread) E(CloseHandle))
