#include "critical_section_cache.h"
#include <assert.h>
#include <stdio.h>
#define THREADS 8
#define ITERATIONS 10000
static unsigned counter;
static pthread_mutex_t *canonical;
static void *worker(void *unused) {
    (void)unused;
    for (unsigned i=0;i<ITERATIONS;i++) {
        pthread_mutex_t *m=skyrim_cs_get(0x1000);
        assert(m==canonical);
        assert(!pthread_mutex_lock(m));
        assert(!pthread_mutex_lock(skyrim_cs_get(0x1000)));
        ++counter;
        assert(!pthread_mutex_unlock(m));
        assert(!pthread_mutex_unlock(m));
        // Repeated unrelated lookups force local cache collisions.
        (void)skyrim_cs_get(0x8000 + (i % 256)*8);
    }
    return NULL;
}
int main(void) {
    canonical=skyrim_cs_get(0x1000);
    uint32_t collision=0x1008;
    while ((skyrim_cs_hash(collision)&63)!=(skyrim_cs_hash(0x1000)&63)) collision+=8;
    assert(skyrim_cs_get(collision)!=canonical);
    assert(skyrim_cs_get(0x1000)==canonical);
    assert(skyrim_cs_get(0)!=canonical);
    pthread_t threads[THREADS];
    for (unsigned i=0;i<THREADS;i++) assert(!pthread_create(&threads[i],NULL,worker,NULL));
    for (unsigned i=0;i<THREADS;i++) assert(!pthread_join(threads[i],NULL));
    assert(counter==THREADS*ITERATIONS);
    puts("PASS: recursive locks, TLS cache collisions, canonical mutex identity and 80000 synchronized increments");
    return 0;
}
