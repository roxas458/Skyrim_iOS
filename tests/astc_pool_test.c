// Exercise the real cache with a tiny loose DDS and a controlled thread budget.
#include <assert.h>
#include <pthread.h>
#include <errno.h>
static int remaining, joined;
static int limited_create(pthread_t *thread, const pthread_attr_t *attr, void *(*run)(void *), void *arg) {
    if (!remaining) return EAGAIN;
    remaining--;
    return pthread_create(thread, attr, run, arg);
}
static int counted_join(pthread_t thread, void **result) {
    joined++;
    return pthread_join(thread,result);
}
#define pthread_create limited_create
#define pthread_join counted_join
#include "../upstream/recomp/host/astc_cache.c"
#undef pthread_create
#undef pthread_join

static void cancel_last(uint32_t done, uint32_t total, const char *name, void *ctx) {
    (void)name;
    if (done == total) __atomic_store_n((int *)ctx, 1, __ATOMIC_RELAXED);
}

int main(int argc, char **argv) {
    assert(argc==2 && !chdir(argv[1]));
    alarm(20);
    setenv("FNV_ASTC_MIN_FREE_MB","0",1);
    assert(!mkdir("Data",0700) && !mkdir("Data/Textures",0700));
    FILE *f=fopen("Data/dummy.bsa","wb");
    assert(f && !fclose(f));
    uint8_t dds[128+32*32*8]={0};
    memcpy(dds,"DDS ",4);
    dds[4]=124; dds[12]=128; dds[16]=128; dds[80]=4;
    memcpy(dds+84,"DXT1",4);
    for (size_t i=128; i<sizeof dds; i++) dds[i]=(uint8_t)(i*11);
    f=fopen("Data/Textures/test.dds","wb");
    assert(f && fwrite(dds,1,sizeof dds,f)==sizeof dds && !fclose(f));
    uint8_t expected[32*32*16],got[sizeof expected];
    bc_to_astc_init();
    bc_to_astc_level(1,dds+128,256,128,128,expected);
    char err[256]={0};
    for (int workers=0; workers<=4; workers++) {
        remaining=workers; joined=0;
        assert(astc_cache_build(".",NULL,NULL,NULL,err,sizeof err));
        assert(joined==workers && astc_cache_open("."));
        assert(astc_cache_lookup(1,dds+128,256,128,128,got,sizeof got));
        assert(!memcmp(expected,got,sizeof got));
        // Simulate a damaged, fully occupied hash table. A miss must return.
        memset(g_cache_slots,0xff,(g_cache_mask+1)*sizeof(*g_cache_slots));
        assert(!astc_cache_lookup(1,dds+128,256,128,128,got,sizeof got));
        astc_cache_close();
    }
    int cancel=0;
    assert(!astc_cache_build(".",&cancel,cancel_last,&cancel,err,sizeof err));
    assert(cancel && astc_cache_is_ready(".") && access("UserDocuments/textures_astc.cache.tmp", F_OK));
    puts("PASS: serial and 1-4 worker ASTC cache, late cancellation preserves previous cache");
}
