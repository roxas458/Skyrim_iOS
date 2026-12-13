// Pipelines are built synchronously on the frame's thread so no draw is ever skipped waiting
// for background compilation. This drives that through the real D3D9 layer and a real Metal
// device, with authored shader bytecode, and checks:
//
//   1. boot prewarm compiles and caches default shader variants;
//   2. forgetting a shader variant and drawing builds the pipeline synchronously and renders
//      the expected colour on the very first draw (never skipped);
//   3. repeating the draw hits the cached pipeline with zero extra compiles;
//   4. drawing into an auxiliary render-target texture also renders on the very first draw.
//
// The shaders are written here as D3D9 bytecode rather than taken from the game: the repository
// holds no game data, and a four-instruction shader is enough to tell one pipeline from another.
#import <Foundation/Foundation.h>
#include "FNVGuestMemory.h"
#include "shims.h"
#include "../upstream/recomp/host/d3d9_metal.m"
#include <assert.h>

uint8_t *MEM;
HostImport host_imports[MAX_IMPORTS];
int host_import_count;
extern D3DState g_d3d;
extern const ShimTable d3d9_shims;
static uint32_t test_stack, device;
static int failures;
enum { TEST_W = 128, TEST_H = 96 };

CAMetalLayer *fnv_surface(id<MTLDevice> d, CGSize s) { (void)d; (void)s; abort(); }
void fnv_resize_surface(CGSize s) { (void)s; }
void fnv_wait_active(void) {}
void input_script_tick(uint64_t f) { (void)f; }
void input_frame_draws(uint64_t n) { (void)n; }
int input_take_dump_request(void) { return 0; }
void rt_trap(CPU *c, int kind, uint32_t address) { (void)c; fprintf(stderr, "unexpected trap %d at %#x\n", kind, address); abort(); }
// The per-frame diagnostics live in host.c, which this fixture does not need.
void host_import_tick(void) {}
int host_import_frame_report(char *out, size_t cap) { if (cap) out[0] = 0; return 0; }
int host_wait_report(char *out, size_t cap) { (void)out; (void)cap; return 0; }
int host_wait_threads(char *out, size_t cap) { (void)out; (void)cap; return 0; }
// Counted in shims_sync.c, which this fixture does not link: a frame here reads no files.
void host_io_totals(uint64_t *ns, uint64_t *bytes, uint32_t *calls) { if (ns) *ns = 0; if (bytes) *bytes = 0; if (calls) *calls = 0; }

static void check(const char *name, int ok) { printf("%s: %s\n", ok ? "PASS" : "FAIL", name); failures += !ok; }
static uint32_t invoke(ShimFn fn, const uint32_t *args, unsigned n) {
    CPU c = {0}; SETREG(&c, R_ESP, test_stack); P32(test_stack, 0x12345678);
    for (unsigned i = 0; i < n; i++) P32(test_stack + 4 + 4 * i, args[i]);
    fn(&c); assert(REG(&c, R_ESP) == test_stack + 4 + 4 * n); return REG(&c, R_EAX);
}
static uint32_t method(uint32_t object, unsigned slot, const uint32_t *extra, unsigned n) {
    uint32_t thunk = G32(G32(object) + 4 * slot), args[16] = {object};
    assert(n < 16 && thunk >= IMPORT_THUNK_BASE && (thunk - IMPORT_THUNK_BASE) % 4 == 0);
    unsigned i = (thunk - IMPORT_THUNK_BASE) / 4; assert(i < (unsigned)host_import_count);
    for (unsigned j = 0; j < n; j++) args[j + 1] = extra[j];
    return invoke(host_imports[i].fn, args, n + 1);
}
#define COM(o, s, ...) method(o, s, (uint32_t[]){__VA_ARGS__}, sizeof((uint32_t[]){__VA_ARGS__}) / 4)
#define HR(o, s, ...) assert(COM(o, s, __VA_ARGS__) == 0)
static uint32_t float_bits(float f) { uint32_t v; memcpy(&v, &f, 4); return v; }

// ---- authored shader bytecode ----------------------------------------------------------------
// Destination/source parameter tokens: bit 31 set, register number in bits 0-10, write mask in
// 16-19, and the register type split across bits 28-30 and 11-12 as D3D9 encodes it.
#define DST(type, num, mask) (0x80000000u | ((uint32_t)(num) & 0x7FF) | (((uint32_t)(mask) & 0xF) << 16) \
                              | ((((uint32_t)(type)) & 7u) << 28) | ((((uint32_t)(type)) & 0x18u) << 8))
#define SRC(type, num)       (0x80000000u | ((uint32_t)(num) & 0x7FF) | (0xE4u << 16) /* .xyzw */ \
                              | ((((uint32_t)(type)) & 7u) << 28) | ((((uint32_t)(type)) & 0x18u) << 8))
#define INS(op, len)         ((uint32_t)(op) | ((uint32_t)(len) << 24))
enum { T_TEMP = 0, T_INPUT, T_CONST, T_ADDR, T_RASTOUT, T_ATTROUT, T_OUTPUT, T_CONSTINT, T_COLOROUT };
enum { O_MOV = 1, O_DCL = 31, O_END = 0xFFFF };

// vs_3_0: dcl_position v0; dcl_position o0; mov o0, v0 -- a pass-through of clip-space positions.
static const uint32_t vs_code[] = {
    0xFFFE0300u,
    INS(O_DCL, 2), 0x80000000u, DST(T_INPUT, 0, 0xF),
    INS(O_DCL, 2), 0x80000000u, DST(T_OUTPUT, 0, 0xF),
    INS(O_MOV, 2), DST(T_OUTPUT, 0, 0xF), SRC(T_INPUT, 0),
    O_END,
};
// ps_3_0: mov oC0, c<n>. Five of them, reading five different constant registers, so that each
// is a different shader with a different translation -- which is what makes them separate
// pipelines rather than one pipeline drawn several times.
static uint32_t ps_code[5][4];
static void build_pixel_shaders(void) {
    for (unsigned i = 0; i < 5; i++) {
        ps_code[i][0] = 0xFFFF0300u;
        ps_code[i][1] = INS(O_MOV, 2);
        ps_code[i][2] = DST(T_COLOROUT, 0, 0xF);
        ps_code[i][3] = SRC(T_CONST, i);
        // The terminator is the fifth token; the array is sized for four, so write the stream out
        // into guest memory with the end token appended there instead.
    }
}
static uint32_t upload_shader(const uint32_t *code, size_t n, int pixel) {
    uint32_t buf = gmalloc((uint32_t)(4 * (n + 1)));
    memcpy(MEM + buf, code, 4 * n);
    P32(buf + (uint32_t)(4 * n), 0x0000FFFFu);                 // END
    uint32_t out = gmalloc(4);
    HR(device, pixel ? 106 : 91, buf, out);                    // CreatePixelShader / CreateVertexShader
    uint32_t o = G32(out); assert(o); gfree(out);
    return o;
}

static void create_device(void) {
    uint32_t d3d = 0;
    for (int i = 0; i < d3d9_shims.count; i++)
        if (!strcmp(d3d9_shims.list[i].name, "Direct3DCreate9"))
            d3d = invoke(d3d9_shims.list[i].fn, (uint32_t[]){32}, 1);
    assert(d3d);
    uint32_t pp = gmalloc(56), out = gmalloc(4); memset(MEM + pp, 0, 56);
    P32(pp, TEST_W); P32(pp + 4, TEST_H); P32(pp + 8, 21); P32(pp + 12, 1); P32(pp + 32, 1);
    HR(d3d, 16, 0, 1, 0, 0, pp, out); device = G32(out); assert(device);
    uint32_t vp = gmalloc(24);
    const uint32_t viewport[6] = {0, 0, TEST_W, TEST_H, 0, 0x3f800000};
    memcpy(MEM + vp, viewport, sizeof viewport);
    HR(device, 47, vp);
    // POSITION as four floats at offset zero of stream zero, then D3DDECL_END.
    const uint8_t elements[16] = {0, 0, 0, 0, 3, 0, 0, 0, 255, 0, 0, 0, 17, 0, 0, 0};
    uint32_t decl = gmalloc(sizeof elements); memcpy(MEM + decl, elements, sizeof elements);
    HR(device, 86, decl, out); HR(device, 87, G32(out));
}

typedef struct { float x, y, z, w; } Vertex;
// One triangle that covers the whole clip-space box, so every pixel of the target is written.
static const Vertex triangle[3] = {{-3, -1, 0, 1}, {3, -1, 0, 1}, {0, 3, 0, 1}};

static unsigned read_w = TEST_W, read_h = TEST_H;      // the size of the target read_pixels last read
static NSData *read_pixels_wh(unsigned w, unsigned h) {
    end_pass(); ensure_cmd();
    NSUInteger level, slice;
    id<MTLTexture> target = surf_target(g_d3d.rt[0], &level, &slice); assert(target);
    NSUInteger pitch = w * 4;
    id<MTLBuffer> buffer = [dev newBufferWithLength:pitch * h options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blitter = [cmd blitCommandEncoder];
    [blitter copyFromTexture:target sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0)
                  sourceSize:MTLSizeMake(w, h, 1) toBuffer:buffer destinationOffset:0
       destinationBytesPerRow:pitch destinationBytesPerImage:pitch * h];
    [blitter endEncoding]; [cmd commit]; [cmd waitUntilCompleted];
    if (cmd.error) fprintf(stderr, "Metal: %s\n", cmd.error.localizedDescription.UTF8String);
    cmd = nil;
    read_w = w; read_h = h;
    return [NSData dataWithBytes:buffer.contents length:pitch * h];
}
static NSData *read_pixels(void) { return read_pixels_wh(TEST_W, TEST_H); }
// Draw the triangle with the given pixel shader and read the middle pixel back.
static void draw_once(uint32_t vs, uint32_t ps) {
    uint32_t data = gmalloc(sizeof triangle); memcpy(MEM + data, triangle, sizeof triangle);
    HR(device, 92, vs); HR(device, 107, ps);
    HR(device, 57, 7, 0); HR(device, 57, 14, 0);          // no depth test, no depth write
    HR(device, 57, 168, 15);                              // write every colour channel
    HR(device, 83, 4, 1, data, (uint32_t)sizeof(Vertex)); // DrawPrimitiveUP, one triangle list
    gfree(data);
}
static void clear_black(void) { HR(device, 43, 0, 0, 1, 0xff000000, float_bits(1), 0); }
static void centre(NSData *d, uint8_t out[4]) { memcpy(out, (const uint8_t *)d.bytes + 4 * ((read_h / 2) * read_w + read_w / 2), 4); }
static int is_black(NSData *d) { uint8_t p[4]; centre(d, p); return !p[0] && !p[1] && !p[2]; }
static int near_bgr(NSData *d, int b, int g, int r) {
    uint8_t p[4]; centre(d, p);
    int ok = abs((int)p[0] - b) <= 8 && abs((int)p[1] - g) <= 8 && abs((int)p[2] - r) <= 8;
    if (!ok) fprintf(stderr, "centre pixel BGRA=%u,%u,%u,%u expected B=%d G=%d R=%d\n", p[0], p[1], p[2], p[3], b, g, r);
    return ok;
}
static void set_ps_const(unsigned reg, float r, float g, float b) {
    uint32_t p = gmalloc(16);
    P32(p, float_bits(r)); P32(p + 4, float_bits(g)); P32(p + 8, float_bits(b)); P32(p + 12, float_bits(1));
    HR(device, 109, reg, p, 1); gfree(p);
}

// ps_3_0: mov oC0, c<n> -- one more pixel shader, for a pipeline nothing above has built.
static uint32_t pixel_shader_for_const(unsigned n) {
    const uint32_t code[4] = {0xFFFF0300u, INS(O_MOV, 2), DST(T_COLOROUT, 0, 0xF), SRC(T_CONST, n)};
    return upload_shader(code, 4, 1);
}
// A render-target texture of the given size, and its one surface, which is what SetRenderTarget takes.
static uint32_t make_target_texture(unsigned w, unsigned h) {
    uint32_t out = gmalloc(4);
    HR(device, 23, w, h, 1, 1, 21, 0, out, 0);       // CreateTexture: one level, D3DUSAGE_RENDERTARGET, A8R8G8B8, default pool
    uint32_t tex = G32(out); assert(tex);
    HR(tex, 18, 0, out);                              // GetSurfaceLevel(0)
    uint32_t surf = G32(out); assert(surf); gfree(out);
    return surf;
}

int main(void) {
    @autoreleasepool {
        setenv("FNV_HEADLESS", "1", 1);
        unsetenv("FNV_NO_PREWARM"); unsetenv("FNV_SHADER_COLD");
        unsetenv("FNV_RECORD"); unsetenv("FNV_DUMP_FRAMES");
        if (!MTLCreateSystemDefaultDevice()) { puts("SKIP: no Metal device; the pipeline path was not exercised."); return 77; }
        MEM = fnv_reserve_guest(); assert(MEM != MAP_FAILED);
        test_stack = gmalloc(256);
        build_pixel_shaders();
        create_device();
        uint32_t vs = upload_shader(vs_code, sizeof vs_code / 4, 0);
        uint32_t ps[5];
        for (unsigned i = 0; i < 5; i++) ps[i] = upload_shader(ps_code[i], 4, 1);
        set_ps_const(0, 1, 0, 0); set_ps_const(1, 0, 1, 0); set_ps_const(2, 0, 0, 1);
        set_ps_const(3, 1, 1, 0); set_ps_const(4, 0, 1, 1);

        // ---- 1: boot prewarm leaves default variants compiled and findable -----------------
        for (int i = 0; i < 1200 && __atomic_load_n(&compile_bg_count, __ATOMIC_RELAXED) < 6; i++) usleep(5000);
        uint32_t plain = shader_var_key(NULL, 0, 0);
        check("the prewarm leaves the vertex shader's default variant compiled and findable",
              shader_var_find(host_shader(vs), plain) != nil);
        check("and the pixel shader's", shader_var_find(host_shader(ps[0]), plain) != nil);

        // ---- 2: a pipeline miss compiles synchronously and renders on the first draw -------
        #define FORGET_VARIANT(o) do { HShader *h_ = host_shader(o); h_->nvar = 0; } while (0)
        FORGET_VARIANT(ps[1]);
        uint64_t fg_before = __atomic_load_n(&compile_fg_count, __ATOMIC_RELAXED);
        uint64_t count_before = pipe_count;
        clear_black(); draw_once(vs, ps[1]);
        NSData *first = read_pixels();
        check("a draw with an uncompiled shader compiles synchronously on the frame's thread",
              __atomic_load_n(&compile_fg_count, __ATOMIC_RELAXED) == fg_before + 1 && pipe_count == count_before + 1);
        check("and renders the expected colour on the very first draw", near_bgr(first, 0, 255, 0));

        // ---- 3: repeated draws reuse the cached pipeline with no further compiles -----------
        fg_before = __atomic_load_n(&compile_fg_count, __ATOMIC_RELAXED);
        count_before = pipe_count;
        for (int i = 0; i < 4; i++) { clear_black(); draw_once(vs, ps[1]); }
        check("a ready pipeline does not recompile on subsequent draws",
              __atomic_load_n(&compile_fg_count, __ATOMIC_RELAXED) == fg_before && pipe_count == count_before);
        check("and keeps rendering the expected colour", near_bgr(read_pixels(), 0, 255, 0));

        // ---- 4: auxiliary and scene-sized render-target textures render immediately --------
        uint32_t backbuffer = 0;
        { uint32_t out = gmalloc(4); HR(device, 18, 0, 0, 0, out); backbuffer = G32(out); gfree(out); assert(backbuffer); }
        uint32_t aux = make_target_texture(TEST_W / 4, TEST_H / 4);
        uint32_t scene = make_target_texture(TEST_W, TEST_H);
        uint32_t psA = pixel_shader_for_const(5), psB = pixel_shader_for_const(6);
        set_ps_const(5, 1, 0, 1); set_ps_const(6, 1, 1, 1);
        for (int i = 0; i < 1200 && __atomic_load_n(&compile_bg_count, __ATOMIC_RELAXED) < 8; i++) usleep(5000);

        FORGET_VARIANT(psA);
        HR(device, 37, 0, aux);
        clear_black(); draw_once(vs, psA);
        check("a draw into an auxiliary texture renders on the first draw",
              near_bgr(read_pixels_wh(TEST_W / 4, TEST_H / 4), 255, 0, 255));

        FORGET_VARIANT(psB);
        HR(device, 37, 0, scene);
        clear_black(); draw_once(vs, psB);
        check("a draw into a scene-sized texture renders on the first draw",
              near_bgr(read_pixels(), 255, 255, 255));

        HR(device, 37, 0, backbuffer);

        // ---- 5: shaders created mid-gameplay do not race with background prewarm ----------
        present_count = 1;
        uint64_t bg_before = __atomic_load_n(&compile_bg_count, __ATOMIC_RELAXED);
        uint32_t psLate = pixel_shader_for_const(7);
        set_ps_const(7, 1, 0.5f, 0);
        usleep(30000);
        check("shaders created after the first frame are not queued for background prewarm",
              __atomic_load_n(&compile_bg_count, __ATOMIC_RELAXED) == bg_before);
        fg_before = __atomic_load_n(&compile_fg_count, __ATOMIC_RELAXED);
        clear_black(); draw_once(vs, psLate);
        check("lazy gameplay shaders still compile synchronously and render on the first draw",
              __atomic_load_n(&compile_fg_count, __ATOMIC_RELAXED) == fg_before + 1 && near_bgr(read_pixels(), 0, 128, 255));
        present_count = 0;

        // ---- 6: MetalFX spatial renders directly into a compatible target without mfx_out --
        if ([MTLFXSpatialScalerDescriptor supportsDevice:dev]) {
            mfx_out = nil; mfx_scaler = nil;
            clear_black(); draw_once(vs, ps[1]);
            HTex *bbTex = host_tex(g_d3d.backbuffer);
            MTLTextureDescriptor *dtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                           width:TEST_W * 2 height:TEST_H * 2 mipmapped:NO];
            dtd.storageMode = MTLStorageModePrivate;
            dtd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            id<MTLTexture> directTex = [dev newTextureWithDescriptor:dtd];
            id<MTLTexture> upscaled = run_metalfx_spatial(bbTex.tex, TEST_W * 2, TEST_H * 2, directTex);
            fprintf(stderr, "[test] MetalFX outputTextureUsage=%lu directTex.usage=%lu\n",
                    (unsigned long)mfx_scaler.outputTextureUsage, (unsigned long)directTex.usage);
            check("MetalFX renders directly into the provided compatible target texture",
                  upscaled == directTex && mfx_out == nil);
            if (cmd) { [cmd commit]; [cmd waitUntilCompleted]; cmd = nil; }
        }
        // ---- 7: sharded binary archive persists across multiple flushes and hits on reload -
        {
            char tmpl[] = "/tmp/fnv-pipe-cache-XXXXXX";
            char *tmpRoot = mkdtemp(tmpl);
            assert(tmpRoot);
            setenv("SKYRIM_ROOT", tmpRoot, 1);
            pipeline_cache_open();

            NSString *cacheDir = [[NSString stringWithUTF8String:tmpRoot] stringByAppendingPathComponent:@"UserDocuments/pipelines_cache"];
            NSFileManager *fm = NSFileManager.defaultManager;

            clear_black(); draw_once(vs, ps[2]);
            check("first uncached pipeline queues for archive write", bin_pending == 1);
            d3d_save_pipeline_cache();
            NSArray<NSString *> *shards1 = [[fm contentsOfDirectoryAtPath:cacheDir error:NULL]
                                            filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH '.metallib'"]];
            check("first pipeline archive flush writes shard 1", shards1.count == 1 && bin_pending == 0);

            clear_black(); draw_once(vs, ps[3]);
            d3d_save_pipeline_cache();
            NSArray<NSString *> *shards2 = [[fm contentsOfDirectoryAtPath:cacheDir error:NULL]
                                            filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH '.metallib'"]];
            check("second pipeline archive flush writes shard 2 without fragment-stage error",
                  shards2.count == 2 && bin_pending == 0);

            // Simulate next launch: reopen from disk, reset in-memory pipe_tab, verify shard hits.
            pipeline_cache_open();
            check("reopening pipeline cache loads both saved shards", bin_read_archives.count == 2);
            memset(pipe_tab, 0, PIPE_TAB * sizeof *pipe_tab);
            ec.pso = nil;
            clear_black(); draw_once(vs, ps[2]);
            int hit2 = near_bgr(read_pixels(), 255, 0, 0);
            clear_black(); draw_once(vs, ps[3]);
            int hit3 = near_bgr(read_pixels(), 0, 255, 255);
            check("reloaded binary archive shards satisfy pipelines cleanly without re-queuing",
                  hit2 && hit3 && bin_pending == 0);

            clear_black(); draw_once(vs, ps[4]);
            d3d_save_pipeline_cache();
            NSArray<NSString *> *shards3 = [[fm contentsOfDirectoryAtPath:cacheDir error:NULL]
                                            filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH '.metallib'"]];
            check("third flush after reload writes shard 3 cleanly", shards3.count == 3 && bin_pending == 0);

            unsetenv("SKYRIM_ROOT");
            [fm removeItemAtPath:[NSString stringWithUTF8String:tmpRoot] error:NULL];
        }
        // A missing command buffer must keep the original frame. Then exercise
        // recovery, including a partial scratch allocation and a mode switch
        // while the first pass is still retained by the command buffer.
        {
            end_pass();
            if (cmd) { [cmd commit]; [cmd waitUntilCompleted]; cmd = nil; }
            id<MTLTexture> src = host_tex(g_d3d.backbuffer).tex;
            assert(src && src.pixelFormat == MTLPixelFormatBGRA8Unorm);
            id<MTLCommandQueue> saved = queue;
            queue = nil;
            select_postprocess(2, 0);
            check("FXAA returns its input if no command buffer is available", run_fxaa(src) == src);
            select_postprocess(1, 0);
            check("SMAA returns its input if no command buffer is available", run_smaa(src) == src);
            queue = saved;
            smaa_weights = nil;
            id<MTLTexture> smooth = run_smaa(src);
            check("SMAA rebuilds incomplete render targets", smooth && smooth == smaa_out && smooth != src);
            select_postprocess(2, 0);
            check("switching to FXAA releases all three SMAA targets", !smaa_edges && !smaa_weights && !smaa_out);
            id<MTLTexture> fx = run_fxaa(src);
            check("FXAA recovers on the next frame", fx && fx == fxaa_out && fx != src);
            select_postprocess(0, 0);
            check("turning off AA releases its targets", !fxaa_out && !smaa_out);
            [cmd commit]; [cmd waitUntilCompleted];
            check("encoded post-processing survives mode changes", cmd.status == MTLCommandBufferStatusCompleted);
            cmd = nil;
        }
        (void)is_black;
    }
    return failures ? 1 : 0;
}
