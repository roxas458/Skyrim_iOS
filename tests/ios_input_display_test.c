#include "FNVPad.h"
#include "FNVDisplay.h"
#include "d3d9_backend.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
int fnv_probe(unsigned);
static unsigned frames;
void d3d_backend_clear(D3DState *s, uint32_t n, uint32_t rects, uint32_t flags,
                       uint32_t color, float z, uint32_t stencil) {
    (void)n; (void)rects; (void)z; (void)stencil;
    assert(s->width==960 && s->height==540 && flags==1);
    // Initial red and green 80, right stick 0.5 and -0.5, movement 0.5.
    ++frames;
    assert(((color>>16)&255)==80+8*frames && ((color>>8)&255)==80+8*frames);
    assert((color&255)==96);
}

static void *change_graphics(void *unused) {
    (void)unused;
    for (int i = 0; i < 100000; ++i) {
        fnv_graphics_set_live(0, 2, 30);
        fnv_graphics_set_live(1, 1, 60);
    }
    return NULL;
}

static void test_graphics(void) {
    FNVGraphicsSnapshot g = fnv_graphics_snapshot();
    assert(g.upscaler == 1 && g.aa == 0 && g.fps_limit == 60);
    fnv_graphics_set_live(-1, 9, 120);
    g = fnv_graphics_snapshot();
    assert(g.upscaler == 0 && g.aa == 0 && g.fps_limit == 60);
    fnv_graphics_set_live(1, 0, 30);
    fnv_graphics_configure(0, 2);
    assert(fnv_graphics_upscaler() == 0 && fnv_graphics_aa() == 2);
    assert(fnv_graphics_snapshot().fps_limit == 30);
    pthread_t writer;
    assert(!pthread_create(&writer, NULL, change_graphics, NULL));
    for (int i = 0; i < 100000; ++i) {
        g = fnv_graphics_snapshot();
        assert((g.upscaler == 0 && g.aa == 2 && g.fps_limit == 30) ||
               (g.upscaler == 1 && g.aa == 1 && g.fps_limit == 60));
    }
    assert(!pthread_join(writer, NULL));
    fnv_graphics_set_live(1, 0, 60);
    puts("PASS: coherent live rendering settings across UI and rendering threads");
}

int main(void) {
    test_graphics();
    fnv_display_configure_scaled(1170,2532,65);
    assert(fnv_output_width()==2532 && fnv_output_height()==1170);
    assert(fnv_display_width()==1644 && fnv_display_height()==760);
    fnv_display_configure_scaled(2532,1170,50);
    assert(fnv_display_width()==1266 && fnv_display_height()==584);
    fnv_use_analog(1);
    fnv_move(0.5f,0); fnv_pad_look(0.5f,0.5f);
    assert(!fnv_probe(3) && frames==3);
    puts("PASS: iPhone 13 scaling and iOS touch through XInput to three null-backend clears");
}
