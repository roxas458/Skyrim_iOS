"""Compile and exercise the real iOS synthetic-runtime diagnostics on the host."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / "probe.c"
    binary = Path(tmp) / "probe"
    source.write_text(r'''
#include "host.h"
#include <assert.h>
#include <stdio.h>
extern int host_wait_report(char *, size_t);
extern int host_wait_threads(char *, size_t);
extern void host_io_totals(uint64_t *, uint64_t *, uint32_t *);
int main(void) {
    char out[2] = {'x', 'y'};
    assert(host_image_base == 0);
    host_import_tick();
    assert(host_import_frame_report(out, sizeof out) == 0 && out[0] == 0 && out[1] == 'y');
    out[0] = 'x';
    assert(host_wait_report(out, sizeof out) == 0 && out[0] == 0);
    out[0] = 'x';
    assert(host_wait_threads(out, sizeof out) == 0 && out[0] == 0);
    assert(host_import_frame_report(NULL, 0) == 0);
    assert(host_wait_report(NULL, 0) == 0);
    assert(host_wait_threads(NULL, 0) == 0);
    uint64_t ns = 1, bytes = 2;
    uint32_t calls = 3;
    host_io_totals(&ns, &bytes, &calls);
    assert(ns == 0 && bytes == 0 && calls == 0);
    host_io_totals(NULL, NULL, NULL);
    puts("PASS: probe runtime diagnostics and missing-image sentinel");
    return 0;
}
''')
    subprocess.run(["cc", "-std=gnu11", "-I", str(ROOT / "upstream/recomp/host"),
                    str(source), str(ROOT / "ios/ProbeRuntime.c"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
