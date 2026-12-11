// Minimal process globals for the synthetic call sequence. The game uses host.c.
#include "host.h"
#include <stdio.h>
#include <stdlib.h>
uint8_t *MEM;
HostImport host_imports[MAX_IMPORTS];
int host_import_count;

// The synthetic renderer probe never loads a PE image or invokes the game host.
// These symbols belong only to the probe build; real game builds link host.c
// and the actual timing/IO shims instead.
uint32_t host_image_base = 0;
void host_import_tick(void) {}
int host_import_frame_report(char *out, size_t cap) {
    if (out && cap) out[0] = '\0';
    return 0;
}
int host_wait_report(char *out, size_t cap) {
    if (out && cap) out[0] = '\0';
    return 0;
}
int host_wait_threads(char *out, size_t cap) {
    if (out && cap) out[0] = '\0';
    return 0;
}
void host_io_totals(uint64_t *ns, uint64_t *bytes, uint32_t *calls) {
    if (ns) *ns = 0;
    if (bytes) *bytes = 0;
    if (calls) *calls = 0;
}

void rt_trap(CPU *cpu, int reason, uint32_t address) {
    (void)cpu;
    fprintf(stderr, "probe trap %d at %#x\n", reason, address);
    abort();
}
