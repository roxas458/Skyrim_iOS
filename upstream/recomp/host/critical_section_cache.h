#pragma once
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>

// Process-lifetime address mapping, as in the original implementation.
// Nodes are never freed, so a per-thread cache can safely retain pointers.
// A miss always uses the same canonical table under its mutex.
#define SKYRIM_CS_BUCKETS 4096u
#define SKYRIM_CS_LOCAL 64u
typedef struct SkyrimCSNode {
    uint32_t address;
    pthread_mutex_t mutex;
    struct SkyrimCSNode *next;
} SkyrimCSNode;
static SkyrimCSNode *skyrim_cs_table[SKYRIM_CS_BUCKETS];
static pthread_mutex_t skyrim_cs_lock = PTHREAD_MUTEX_INITIALIZER;
static _Thread_local SkyrimCSNode *skyrim_cs_local[SKYRIM_CS_LOCAL];

static inline uint32_t skyrim_cs_hash(uint32_t a) {
    a ^= a >> 16;
    a *= 0x7feb352du;
    a ^= a >> 15;
    return a;
}
static inline pthread_mutex_t *skyrim_cs_get(uint32_t address) {
    uint32_t h = skyrim_cs_hash(address);
    unsigned slot = h & (SKYRIM_CS_LOCAL - 1);
    SkyrimCSNode *n = skyrim_cs_local[slot];
    if (n && n->address == address) return &n->mutex;

    unsigned b = h & (SKYRIM_CS_BUCKETS - 1);
    pthread_mutex_lock(&skyrim_cs_lock);
    n = skyrim_cs_table[b];
    while (n && n->address != address) n = n->next;
    if (!n) {
        n = calloc(1, sizeof *n);
        if (!n) abort();
        n->address = address;
        pthread_mutexattr_t attr;
        if (pthread_mutexattr_init(&attr)) abort();
        if (pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE)) abort();
        if (pthread_mutex_init(&n->mutex, &attr)) abort();
        pthread_mutexattr_destroy(&attr);
        n->next = skyrim_cs_table[b];
        skyrim_cs_table[b] = n;
    }
    pthread_mutex_unlock(&skyrim_cs_lock);
    skyrim_cs_local[slot] = n;
    return &n->mutex;
}
