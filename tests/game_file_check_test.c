#include "FNVGameFileCheck.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    uint8_t bsa[36] = {'B','S','A',0,104,0,0,0,36,[16]=1,[20]=2,[24]=10,[28]=11};
    uint8_t esm[30] = {'T','E','S','4',18,[20]=43,[24]='H','E','D','R',12,0};
    for (size_t n = 0; n < sizeof bsa; ++n) {
        assert(!fnv_le_archive_header(bsa, n, UINT64_MAX));
        if (n < sizeof esm) assert(!fnv_le_master_header(esm, n, UINT64_MAX));
    }
    assert(fnv_le_archive_header(bsa, sizeof bsa, 105));
    assert(!fnv_le_archive_header(bsa, sizeof bsa, 104));
    bsa[4] = 105;
    assert(!fnv_le_archive_header(bsa, sizeof bsa, UINT64_MAX));
    bsa[4] = 104;
    memset(bsa+16, 255, 16);
    assert(!fnv_le_archive_header(bsa, sizeof bsa, UINT32_MAX));
    assert(fnv_le_master_header(esm, sizeof esm, 42));
    assert(!fnv_le_master_header(esm, sizeof esm, 41));
    esm[20] = 44;
    assert(!fnv_le_master_header(esm, sizeof esm, 42));
    esm[20] = 43;
    memset(esm+4, 255, 4);
    assert(!fnv_le_master_header(esm, sizeof esm, UINT32_MAX));
    puts("PASS: LE inventory detects short reads, impossible table sizes and incompatible versions");
}
