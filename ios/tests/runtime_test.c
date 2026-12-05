#include "../src/runtime_validation.h"
#include <stdio.h>
int main(void) {
    SkyrimRuntimeValidation r = skyrim_runtime_validate();
    printf("reserve=%d heap=%d virtual=%d x87=%d threads=%d monotonic=%d\n",
           r.reserve, r.heap, r.virtual_alloc, r.x87, r.threads, r.monotonic);
    return !r.passed;
}
