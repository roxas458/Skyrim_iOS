#include "rt.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sched.h>
uint8_t *MEM;
int64_t rt_budget;
static void first(CPU *c){c->r[0]=1;}
static void second(CPU *c){c->r[0]=2;}
static void outside(CPU *c){c->r[0]=3;}
const uint32_t rt_fn_addr[]={0x00400000u,0x00401001u,0x02000000u};
const GuestFn rt_fn_ptr[]={first,second,outside};
const int rt_fn_count=3;
extern int rt_has_fn(uint32_t);
void rt_trap(CPU *c,int code,uint32_t addr){(void)c;(void)code;(void)addr;abort();}
void rt_import_call(CPU *c,uint32_t a){assert(a==0xFEE00000u);c->r[0]=4;}
void rt_skse_call(CPU *c,uint32_t a){assert(a==0xFEE10000u);c->r[0]=5;}
void rt_fallback(CPU *c,uint32_t a){assert(a==0x00401002u);c->r[0]=6;}
static unsigned ready,go;
static void *worker(void *unused){
    (void)unused;
    __atomic_add_fetch(&ready,1,__ATOMIC_RELEASE);
    while(!__atomic_load_n(&go,__ATOMIC_ACQUIRE))sched_yield();
    CPU c={0};
    for(unsigned i=0;i<10000;i++){
        rt_call(&c,0x00400000u);assert(c.r[0]==1);
        rt_call(&c,0x00401001u);assert(c.r[0]==2);
        rt_call(&c,0x02000000u);assert(c.r[0]==3);
        assert(!rt_has_fn(0x00401002u));
    }
    return NULL;
}
int main(void){
    pthread_t workers[8];
    for(unsigned i=0;i<8;i++)assert(!pthread_create(&workers[i],NULL,worker,NULL));
    while(__atomic_load_n(&ready,__ATOMIC_ACQUIRE)<8)sched_yield();
    __atomic_store_n(&go,1,__ATOMIC_RELEASE);
    for(unsigned i=0;i<8;i++)assert(!pthread_join(workers[i],NULL));
    CPU c={0};
    rt_call(&c,0xFEE00000u);assert(c.r[0]==4);
    rt_call(&c,0xFEE10000u);assert(c.r[0]==5);
    rt_call(&c,0x00401002u);assert(c.r[0]==6);
    puts("PASS: concurrent cold dispatch, 240000 guest calls, imports, SKSE and fallback");
    return 0;
}
