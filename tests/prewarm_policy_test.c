#include "prewarm_policy.h"
#include <assert.h>
#include <stdio.h>
int main(void) {
    assert(skyrim_prewarm_workers(8,0,0)==4);
    assert(skyrim_prewarm_workers(6,1,0)==2);
    assert(skyrim_prewarm_workers(8,2,0)==1);
    assert(skyrim_prewarm_workers(8,3,0)==1);
    assert(skyrim_prewarm_workers(8,0,1)==1);
    assert(skyrim_prewarm_workers(4,0,0)==2);
    assert(skyrim_prewarm_workers(2,0,0)==1);
    assert(skyrim_prewarm_workers(0,0,0)==1);
    puts("PASS: bounded shader worker policy across CPU, thermal and Low Power states");
    return 0;
}
