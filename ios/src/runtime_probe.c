#define _DEFAULT_SOURCE
#include "runtime_probe.h"
#include <errno.h>
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>

SkyrimIOSProbe skyrim_ios_probe(void) {
    SkyrimIOSProbe r = {0};
#if defined(__aarch64__) || defined(__arm64__)
    r.arm64 = 1;
#endif
    long page = sysconf(_SC_PAGESIZE);
    if (page <= 0) { r.error_code = EINVAL; return r; }
    r.page_size = (size_t)page;
    if (sizeof(size_t) < 8) { r.error_code = ENOTSUP; return r; }
    // Reserve guest-sized virtual space, without committing 4 GiB of RAM.
    // Never allocate executable memory; this is a data-only smoke test.
    size_t span = (size_t)UINT64_C(0x100000000);
    unsigned char *mem = mmap(NULL, span, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) { r.error_code = errno; return r; }
    r.address_space_ok = 1;
    unsigned char *last = mem + span - r.page_size;
    if (mprotect(mem, r.page_size, PROT_READ | PROT_WRITE) != 0 ||
        mprotect(last, r.page_size, PROT_READ | PROT_WRITE) != 0) {
        r.error_code = errno;
    } else {
        volatile unsigned char *a = mem, *b = last;
        *a = 0x5a; *b = 0xa5;
        r.read_write_ok = (*a == 0x5a && *b == 0xa5);
        if (!r.read_write_ok) r.error_code = EIO;
    }
    if (munmap(mem, span) != 0 && !r.error_code) r.error_code = errno;
    return r;
}
