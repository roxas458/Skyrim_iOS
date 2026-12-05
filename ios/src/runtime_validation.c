#define _GNU_SOURCE
#include "runtime_validation.h"
#include "rt.h"
#include "ios_host.h"
#include <math.h>

/* Diagnostic executable only. Real engine main owns MEM when it is linked. */
uint8_t *MEM;
int g_log_level = 1;
static SkyrimRuntimeValidation result;
static pthread_once_t once = PTHREAD_ONCE_INIT;
typedef struct { uint64_t id; int ok; } Worker;
static void *worker(void *opaque) {
    Worker *w = opaque;
    w->id = ios_host_thread_id();
    uint32_t p = gmalloc(128);
    if (p) {
        M32(p) = 0xdeadbeefu;
        w->ok = M32(p) == 0xdeadbeefu;
        gfree(p);
    }
    return NULL;
}
static void validate_once(void) {
    MEM = ios_guest_reserve();
    if (!MEM) return;
    result.reserve = 1;
    int rejected = !gvalloc(0,0) && !gvalloc(0,UINT32_MAX) && !gmalloc(UINT32_MAX);
    uint32_t a = gmalloc(80), b = gmalloc(128);
    if (a && b && a != b && !(a & 15u) && !(b & 15u)) {
        M32(a) = 0x12345678;
        uint32_t c = grealloc(a, 256);
        if (c) {
            result.heap = M32(c) == 0x12345678 && gsize(c) >= 256;
            a = c;
        }
    }
    if (a) gfree(a);
    if (b) gfree(b);
    uint32_t v = gvalloc(0, 0x10000);
    if (v) {
        M32(v) = 0xfedcba98u;
        M8(v + 0xffffu) = 0x5a;
        gvfree(v);
        uint32_t w = gvalloc(0, 0x10000);
        if (w) {
            result.virtual_alloc = rejected && w == v && M32(w) == 0 && M8(w + 0xffffu) == 0 && !gvalloc(w + 0x8000,0x10000);
            gvfree(w);
        }
    }
    uint32_t f = gmalloc(32);
    if (f) {
        f80_store(f, -123.125);
        result.x87 = f80_load(f) == -123.125;
        f80_store(f, INFINITY);
        result.x87 = result.x87 && isinf(f80_load(f));
        f80_store(f, -0.0);
        result.x87 = result.x87 && signbit(f80_load(f));
        gfree(f);
    }
    Worker w[2] = {{0}};
    pthread_t t[2];
    int e0 = pthread_create(&t[0], NULL, worker, &w[0]);
    int e1 = pthread_create(&t[1], NULL, worker, &w[1]);
    if (!e0) pthread_join(t[0], NULL);
    if (!e1) pthread_join(t[1], NULL);
    result.threads = !e0 && !e1 && w[0].ok && w[1].ok &&
                     w[0].id && w[1].id && w[0].id != w[1].id;
    uint64_t start = ios_monotonic_ns();
    struct timespec delay = {0, 1000000};
    nanosleep(&delay, NULL);
    uint64_t end = ios_monotonic_ns();
    result.monotonic = start && end > start;
    int release_ok = ios_guest_release(MEM) == 0;
    MEM = NULL;
    result.passed = release_ok && result.reserve && result.heap &&
        result.virtual_alloc && result.x87 && result.threads && result.monotonic;
}
SkyrimRuntimeValidation skyrim_runtime_validate(void) {
    pthread_once(&once, validate_once);
    return result;
}
