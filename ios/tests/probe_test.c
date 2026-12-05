#include "../src/runtime_probe.h"
#include <stdio.h>
int main(void) {
    SkyrimIOSProbe r = skyrim_ios_probe();
    printf("arm64=%d page=%zu reserved=%d rw=%d error=%d\n",
           r.arm64, r.page_size, r.address_space_ok, r.read_write_ok, r.error_code);
    return !(r.page_size && r.address_space_ok && r.read_write_ok && !r.error_code);
}
