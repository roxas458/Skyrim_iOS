/* Darwin host adapters; only selected by SKYRIM_IOS builds. */
#pragma once
#include <errno.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <pthread.h>
#include <time.h>

#define IOS_GUEST_SPAN UINT64_C(0x100000000)
#define IOS_GUEST_GUARD 0x10000u

/* Guest addresses remain offsets, not native pointers. No executable mapping. */
static inline uint8_t *ios_guest_reserve(void) {
    long page = sysconf(_SC_PAGESIZE);
    if (sizeof(size_t) < 8 || page <= 0 ||
        IOS_GUEST_GUARD % (size_t)page) {
        errno = ENOTSUP;
        return NULL;
    }
    uint8_t *mem = mmap(NULL, (size_t)IOS_GUEST_SPAN, PROT_READ | PROT_WRITE,
                        MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) return NULL;
    if (mprotect(mem, IOS_GUEST_GUARD, PROT_NONE) != 0) {
        int error = errno;
        munmap(mem, (size_t)IOS_GUEST_SPAN);
        errno = error;
        return NULL;
    }
    return mem;
}
static inline int ios_guest_release(uint8_t *mem) {
    return munmap(mem, (size_t)IOS_GUEST_SPAN);
}
/* Darwin MADV_DONTNEED does not promise zero-filled reuse. Explicitly zero.
 * This intentionally trades physical memory reclamation for correctness. */
static inline void ios_guest_clear(void *mem, size_t size) {
    memset(mem, 0, size);
}
static inline uint64_t ios_host_thread_id(void) {
#if defined(__APPLE__)
    uint64_t tid = 0;
    return pthread_threadid_np(NULL, &tid) == 0 ? tid : 0;
#elif defined(__linux__)
    return (uint64_t)(uintptr_t)pthread_self();
#else
    return 0;
#endif
}
static inline uint64_t ios_monotonic_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return 0;
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}
