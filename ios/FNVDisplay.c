#include "FNVDisplay.h"
#include <stdatomic.h>

// Configured on the UI thread before the guest starts.
//
// Ported from the macOS display layer, which carries the Skyrim-specific scaled
// render path, plus the iPad-specific landscape normalisation from the original
// iOS shim. The panel is the output size; the guest renders smaller and MetalFX
// upscales, which is the main performance lever on A-series hardware.
static unsigned width = 1280, height = 720, client_width = 1280, client_height = 720;
static unsigned output_width = 0, output_height = 0;
static int display_refresh_hz = 60;

// Unlike the dimensions, live rendering options change while Metal reads them
// on a different thread. A single atomic word publishes a coherent snapshot
// without synchronizing any other state. Defaults: MetalFX, AA off, 60 FPS.
static _Atomic uint32_t live_graphics = 1u | (60u << 8);

void fnv_display_configure_scaled(unsigned native_w, unsigned native_h, unsigned scale_pct) {
    if (!native_w || !native_h) return;

    // The guest is a landscape PC game; the panel may be reported portrait-first.
    if (native_w < native_h) { unsigned t = native_w; native_w = native_h; native_h = t; }

    unsigned ow = (native_w / 2u) * 2u;
    unsigned oh = (native_h / 2u) * 2u;
    if (ow < 640u) ow = 640u;
    if (oh < 480u) oh = 480u;
    output_width = ow;
    output_height = oh;

    if (scale_pct == 0u) scale_pct = 100u;
    if (scale_pct < 50u) scale_pct = 50u;
    if (scale_pct > 100u) scale_pct = 100u;

    unsigned rw = ((ow * scale_pct / 100u) / 2u) * 2u;
    unsigned rh = ((oh * scale_pct / 100u) / 2u) * 2u;
    if (rw < 640u) rw = 640u;
    if (rh < 480u) rh = 480u;
    if (rw > ow) rw = ow;
    if (rh > oh) rh = oh;

    width = client_width = rw;
    height = client_height = rh;
}

void fnv_display_configure(unsigned nw, unsigned nh) {
    fnv_display_configure_scaled(nw, nh, 100u);
}

unsigned fnv_display_width(void) { return width; }
unsigned fnv_display_height(void) { return height; }
unsigned fnv_output_width(void) { return output_width; }
unsigned fnv_output_height(void) { return output_height; }

void fnv_display_client(unsigned w, unsigned h) {
    if (w && h) { client_width = w; client_height = h; }
}

unsigned fnv_client_width(void) { return client_width; }
unsigned fnv_client_height(void) { return client_height; }

void fnv_display_set_refresh(int hz) { if (hz > 0) display_refresh_hz = hz; }
int fnv_display_refresh(void) { return display_refresh_hz; }

void fnv_graphics_set_live(int upscaler, int aa, unsigned fps_limit) {
    uint32_t value = (upscaler == 1) |
                     ((aa == 1 || aa == 2 ? (uint32_t)aa : 0u) << 1) |
                     ((fps_limit == 30 ? 30u : 60u) << 8);
    atomic_store_explicit(&live_graphics, value, memory_order_relaxed);
}
FNVGraphicsSnapshot fnv_graphics_snapshot(void) {
    uint32_t value = atomic_load_explicit(&live_graphics, memory_order_relaxed);
    return (FNVGraphicsSnapshot){ (int)(value & 1u), (int)((value >> 1) & 3u), value >> 8 };
}
void fnv_graphics_configure(int upscaler, int aa) {
    fnv_graphics_set_live(upscaler, aa, fnv_graphics_snapshot().fps_limit);
}
int fnv_graphics_upscaler(void) { return fnv_graphics_snapshot().upscaler; }
int fnv_graphics_aa(void) { return fnv_graphics_snapshot().aa; }

// Keep the established guest adapter identity stable. Skyrim's startup compares it
// with sD3DDevice before deciding whether to tear down workers and invoke the launcher.
const char *fnv_display_adapter_description(void) { return "NVIDIA GeForce GTX 580"; }
