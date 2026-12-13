// Metal backend for the D3D9 layer (overrides the weak null backend).
//
// Model: every draw reads the guest-side D3D state (D3DState) and guest resources directly.
//  - textures/surfaces: one MTLTexture per guest surface/texture object, created on first use;
//    CPU-written levels are re-uploaded when marked dirty (Unlock / DDS load / UpdateSurface).
//  - vertex/index data: static buffers get their own MTLBuffer, re-created (not overwritten, so
//    in-flight frames keep the old contents) when the game unlocks them. D3DUSAGE_DYNAMIC buffers,
//    and static ones the game keeps rewriting, are copied per draw into a per-frame ring buffer.
//  - shaders: translated on first use by sm2msl; pipelines keyed by (vs, ps, vertex layout, render
//    target formats, blend state, sample count).
#import "FNVSurface.h"
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#include <TargetConditionals.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#include <pthread.h>
#include <errno.h>
#include <time.h>
#include <math.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include "d3d9_backend.h"
#include "host.h"
#include "sm2msl.h"
#include "input.h"
#include "bc_to_astc.h"
#include "astc_cache.h"
#include "sampler_key.h"
#include "metal_resource_keys.h"
#include "metal_memory_policy.h"
#include "metal_geometry.h"
#include "frame_pacing_policy.h"

static BOOL depth_renderable(MTLPixelFormat f);

#if TARGET_OS_IOS || TARGET_OS_MACCATALYST
#include "FNVDisplay.h"
#else
extern unsigned fnv_output_width(void);
extern unsigned fnv_output_height(void);
extern int fnv_display_refresh(void);
extern int fnv_graphics_upscaler(void);
extern int fnv_graphics_aa(void);
#endif

// ---- guest object layout (mirrors d3d9.c) ---------------------------------------------------------
#define OBJ_KIND(o) G32((o) + 8)
#define OBJ_F(o, i) ((o) + 16 + 4 * (i))
enum { K_TEX = 1, K_CUBE, K_VOL, K_SURF, K_VB, K_IB, K_DECL, K_VS, K_PS };
enum { S_W, S_H, S_FMT, S_USAGE, S_POOL, S_DATA, S_PITCH, S_CONT, S_MS, S_LEVEL, S_DIRTY, S_HOST };
enum { T_W, T_H, T_LEVELS, T_FMT, T_USAGE, T_POOL, T_SURFS, T_FACES, T_LOD, T_DIRTY, T_HOST };
enum { B_LEN, B_USAGE, B_FMT, B_POOL, B_DATA, B_HOST, B_DIRTY, B_UPS };
#define FCC(a, b, c_, d) ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c_) << 16) | ((uint32_t)(d) << 24))

// ---- host-side state ------------------------------------------------------------------------------
// Guards the shader variant caches shared between the frame's thread and boot prewarm threads.
static pthread_mutex_t pipe_lock = PTHREAD_MUTEX_INITIALIZER;
static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static CAMetalLayer *layer;

static id<MTLCommandBuffer> cmd;
static id<MTLRenderCommandEncoder> enc;
static uint32_t enc_rt[4], enc_ds;
static dispatch_semaphore_t inflight;
#ifdef FNV_PROBE
#define RING_SIZE (4u << 20)
#else
#define RING_SIZE (192u << 20)
#endif
static id<MTLBuffer> ring[3];
static uint32_t ring_capacity = RING_SIZE;
static uint32_t ring_idx, ring_off;
static uint64_t ring_spill_bytes;
// ---- encoder state cache: skip Metal calls that would set what is already set in this encoder ----
static struct {
    __unsafe_unretained id pso, dss;
    int fixed_valid; uint32_t sref, cull, fill; float bias, slope; MTLViewport vp; MTLScissorRect sc; uint32_t bc;
    __unsafe_unretained id vbuf[32], fbuf[4]; NSUInteger voff[32], foff[4];
    int vb_valid[32], fb_valid[32];                 // set*Bytes slots: content below is current
    NSUInteger vbyte_len[32], fbyte_len[4];
    uint8_t vbytes[32][256], fbytes[4][256];
    __unsafe_unretained id ftex[16], fsamp[32], vtex[4], vsamp[4];
} ec;
static void ec_reset(void) { memset(&ec, 0, sizeof ec); }
static void ec_vbuf(id<MTLBuffer> b, NSUInteger off, int i) {
    if (ec.vbuf[i] == b) { if (ec.voff[i] != off) { [enc setVertexBufferOffset:off atIndex:i]; ec.voff[i] = off; } return; }
    [enc setVertexBuffer:b offset:off atIndex:i]; ec.vbuf[i] = b; ec.voff[i] = off; ec.vb_valid[i] = 0;
}
static void ec_fbuf(id<MTLBuffer> b, NSUInteger off, int i) {
    if (ec.fbuf[i] == b) { if (ec.foff[i] != off) { [enc setFragmentBufferOffset:off atIndex:i]; ec.foff[i] = off; } return; }
    [enc setFragmentBuffer:b offset:off atIndex:i]; ec.fbuf[i] = b; ec.foff[i] = off; ec.fb_valid[i] = 0;
}
static void ec_vbytes(const void *p, NSUInteger n, int i) {        // n <= 256
    if (ec.vb_valid[i] && ec.vbyte_len[i] == n && !memcmp(ec.vbytes[i], p, n)) return;
    [enc setVertexBytes:p length:n atIndex:i]; memcpy(ec.vbytes[i], p, n); ec.vb_valid[i] = 1; ec.vbyte_len[i] = n; ec.vbuf[i] = nil;
}
static void ec_fbytes(const void *p, NSUInteger n, int i) {        // i < 4, n <= 256
    if (ec.fb_valid[i] && ec.fbyte_len[i] == n && !memcmp(ec.fbytes[i], p, n)) return;
    [enc setFragmentBytes:p length:n atIndex:i]; memcpy(ec.fbytes[i], p, n); ec.fb_valid[i] = 1; ec.fbyte_len[i] = n; ec.fbuf[i] = nil;
}
// host objects live in a plain array; the guest object stores index+1 in its *_HOST field
// host objects: a plain table of +1-retained pointers; the guest object stores index+1 in its *_HOST
// field. Lookups return unretained pointers (no ARC traffic on the per-draw path).
static void **hostp; static uint32_t hostn, hostcap, *host_free, host_nfree, host_freecap;
static uint32_t host_field(uint32_t o) {
    uint32_t k = OBJ_KIND(o);
    if (k == K_TEX || k == K_CUBE) return OBJ_F(o, T_HOST);
    if (k == K_SURF) return OBJ_F(o, S_HOST);
    if (k == K_VB || k == K_IB) return OBJ_F(o, B_HOST);
    return OBJ_F(o, 2);                                       // shaders: code, ntok, host
}
static inline void *host_get(uint32_t o) { uint32_t i = G32(host_field(o)); return i ? hostp[i - 1] : NULL; }
static int host_set(uint32_t o, id v) {
    uint32_t i = G32(host_field(o));
    if (i) { if (hostp[i - 1]) CFRelease(hostp[i - 1]); hostp[i - 1] = (void *)CFBridgingRetain(v); return 1; }   // replace
    if (host_nfree) i = host_free[--host_nfree];
    else {
        if (hostn == hostcap) {
            uint32_t cap = hostcap ? hostcap * 2 : 4096;
            if (cap <= hostcap) return 0;
            void **grown = realloc(hostp, sizeof *hostp * cap);
            if (!grown) return 0;
            hostp = grown; hostcap = cap;
        }
        i = hostn++;
    }
    hostp[i] = (void *)CFBridgingRetain(v);
    P32(host_field(o), i + 1);
    return 1;
}
static void host_drop(uint32_t o) {
    uint32_t i = G32(host_field(o));
    if (!i) return;
    if (hostp[i - 1]) CFRelease(hostp[i - 1]);
    hostp[i - 1] = NULL;
    P32(host_field(o), 0);
    if (host_nfree == host_freecap) {
        uint32_t cap = host_freecap ? host_freecap * 2 : 4096;
        if (cap <= host_freecap) return;
        uint32_t *grown = realloc(host_free, sizeof *host_free * cap);
        if (!grown) return; // the resource is released even when we cannot reuse its slot
        host_free = grown; host_freecap = cap;
    }
    host_free[host_nfree++] = i - 1;
}

static uint64_t ff_skipped, draws_done, draws_encoded;   // draws_done is reset for the fps line; draws_encoded never is
static int rt_colorfill;                                   // set around ColorFill so FNV_RT_DIAG can say so
static uint64_t present_count;                             // presented frames (defined with the pipeline deadline below)
static int trace_metal;
static pthread_mutex_t blk;
static pthread_once_t blk_once = PTHREAD_ONCE_INIT;
static void blk_init(void) { pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE); pthread_mutex_init(&blk, &a); }
#define LOCKED_BEGIN pthread_once(&blk_once, blk_init); pthread_mutex_lock(&blk);
#define LOCKED_END pthread_mutex_unlock(&blk);

// ---- formats ----------------------------------------------------------------------------------------
// bc: when the GPU has no BC support we transcode to hardware ASTC 4x4 (if supported) or decode on CPU.
typedef struct { MTLPixelFormat pf; MTLTextureSwizzleChannels sw; int has_sw; int bc; } Fmt;
static int bc_ok = 1;   // MTLDevice.supportsBCTextureCompression, resolved at device creation
static int astc_ok = 0; // MTLGPUFamilyApple2+, enables BC1-BC5 -> ASTC 4x4 hardware sampling

// ---- on-disk pipeline cache --------------------------------------------------------------------
// Skyrim compiles a new shader permutation the first time an effect appears, which shows up as a
// multi-hundred-millisecond hitch mid-combat. A binary archive keeps the compiled pipelines across
// launches so the hitch is paid once, on the first run, instead of every session.
static NSMutableArray<id<MTLBinaryArchive>> *bin_read_archives;
static id<MTLBinaryArchive> bin_write_archive;
static NSString *bin_cache_dir;
static uint32_t bin_shard_seq;
static int bin_pending;                       // pipelines added since the last write
// The archive has a lock of its own, and this is the whole reason for it. Adding a pipeline and
// serialising the archive used to happen under pipe_lock, and pipe_lock is what the frame's
// thread takes when a draw meets a pipeline the session has never built -- shader_var_find twice
// and pipe_post once, in setup_draw. So the two ends met exactly at first sight: a new effect
// asks for a pipeline, and the frame's thread stops on the lock for as long as the archiver
// takes. Nothing reported it, because the serialising runs inside MTLCompilerService -- another
// process -- so the frame burned no CPU here, waited in no shim, read no file and compiled
// nothing on its own thread. That is the hitch the device logs have been showing all along.
static pthread_mutex_t bin_lock = PTHREAD_MUTEX_INITIALIZER;
static int bin_batch;                         // FNV_PIPELINE_CACHE_BATCH: write every n, 0 = never in play

static void pipeline_cache_open(void) {
    const char *root = getenv("SKYRIM_ROOT");
    if (!root) return;
    const char *mode = getenv("FNV_PIPELINE_CACHE");
    if (mode && !strcmp(mode, "off")) {
        fprintf(stderr, "[metal] pipeline cache off (FNV_PIPELINE_CACHE=off)\n");
        return;
    }
    // Writing every 25 pipelines was the old behaviour and it is what froze the frame. 0 means
    // the archive is only written when the game is leaving the screen; a number restores the
    // old batching so the two can be compared inside one installation.
    { const char *b = getenv("FNV_PIPELINE_CACHE_BATCH"); if (b) bin_batch = atoi(b); }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *userDocs = [[NSString stringWithUTF8String:root] stringByAppendingPathComponent:@"UserDocuments"];
    NSString *dir = [userDocs stringByAppendingPathComponent:@"pipelines_cache"];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];

    pthread_mutex_lock(&bin_lock);
    bin_read_archives = [NSMutableArray array];
    bin_write_archive = nil;
    bin_cache_dir = dir;
    bin_pending = 0;

    // Load write-once shard archives (newest 64 kept; stale/corrupt shards deleted) plus legacy single file.
    NSMutableArray<NSString *> *shardNames = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
        if ([name hasSuffix:@".tmp.metallib"]) {
            [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:NULL];
            continue;
        }
        if ([name hasSuffix:@".metallib"]) [shardNames addObject:name];
    }
    [shardNames sortUsingSelector:@selector(compare:)];
    while (shardNames.count > 64) {
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:shardNames[0]] error:NULL];
        [shardNames removeObjectAtIndex:0];
    }
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *legacyPath = [userDocs stringByAppendingPathComponent:@"pipelines.metallib"];
    if ([fm fileExistsAtPath:legacyPath]) [paths addObject:legacyPath];
    for (NSString *name in shardNames) [paths addObject:[dir stringByAppendingPathComponent:name]];

    for (NSString *path in paths) {
        MTLBinaryArchiveDescriptor *rd = [MTLBinaryArchiveDescriptor new];
        rd.url = [NSURL fileURLWithPath:path];
        id<MTLBinaryArchive> ar = [dev newBinaryArchiveWithDescriptor:rd error:NULL];
        if (ar) {
            [bin_read_archives addObject:ar];
        } else {
            [fm removeItemAtPath:path error:NULL];
        }
    }

    NSError *e = nil;
    bin_write_archive = [dev newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:&e];
    NSUInteger nShards = bin_read_archives.count;
    BOOL ready = (bin_write_archive != nil || nShards > 0);
    pthread_mutex_unlock(&bin_lock);
    fprintf(stderr, "[metal] pipeline cache %s (%lu shard(s), %s)\n",
            ready ? "ready" : "unavailable",
            (unsigned long)nShards,
            ready ? dir.UTF8String : (e.localizedDescription.UTF8String ?: "?"));
}

// IT IS ALSO THE IN-PLAY HITCH, and that is now measured rather than suspected.
// serializeToURL rewrites the whole archive, so it costs what the archive holds. Measured
// against a real MTLBinaryArchive on an M-series Mac, which is faster than the iPad: 52 ms at
// 25 pipelines, 119 ms at 100, 330 ms at 360, 491 ms at 500, growing in a straight line -- and
// addRenderPipelineFunctions is another 1.6-3 ms per pipeline on top. The device reaches 360
// pipelines in a two-minute run and its archive file, carried over from earlier sessions, is
// 5.4 MB.
//
// Against the frame reports from the iPad: every in-play hitch in every effect and combat run
// sits in the same frame as one of these writes. In effectprobe, 13 hitches totalling 4582 ms
// are paired with a write and the only three left over are the boot frame, the save load and
// the cell load. Across the earlier runs the number of write attempts matches the number of
// hitches to within one (12/13, 12/12, 28/27, 23/22) -- including the pair of runs that was
// read as proving the hitch is the asset load, where compiling got thirteen times cheaper and
// the hitches did not move. They did not move because the write count did not move: a write
// happens per 25 new pipelines whatever the shader cache holds.
//
// So the archive is not written during play any more. It is written when the game leaves the
// screen, and FNV_PIPELINE_CACHE_BATCH restores the old behaviour for a comparison.
//
// Apple's MTLBinaryArchive archiver fails with "expecting 'fragment' stage in pipeline no. N"
// whenever serializeToURL: is called on an archive loaded from disk or already serialized once.
// Keeping loaded shards read-only and serializing newly compiled pipelines into write-once shard
// files avoids re-packing existing binaries and succeeds reliably across any number of flushes.
static void pipeline_cache_write(void);                  // caller holds bin_lock
static void pipeline_cache_write(void) {
    if (!bin_write_archive || !bin_cache_dir || !bin_pending) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    uint64_t ts = (uint64_t)clock_gettime_nsec_np(CLOCK_REALTIME);
    uint32_t seq = ++bin_shard_seq;
    NSString *stem = [NSString stringWithFormat:@"shard_%016llx_%04u", (unsigned long long)ts, seq];
    NSString *tmpPath = [bin_cache_dir stringByAppendingPathComponent:[stem stringByAppendingString:@".tmp.metallib"]];
    NSString *finalPath = [bin_cache_dir stringByAppendingPathComponent:[stem stringByAppendingString:@".metallib"]];
    [fm removeItemAtPath:tmpPath error:NULL];

    NSError *e = nil;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    BOOL ok = [bin_write_archive serializeToURL:[NSURL fileURLWithPath:tmpPath] error:&e];
    double ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6;
    if (ok) {
        if ([fm moveItemAtPath:tmpPath toPath:finalPath error:&e]) {
            fprintf(stderr, "[metal] pipeline cache written (+%d) in %.1f ms\n", bin_pending, ms);
            MTLBinaryArchiveDescriptor *rd = [MTLBinaryArchiveDescriptor new];
            rd.url = [NSURL fileURLWithPath:finalPath];
            id<MTLBinaryArchive> ro = [dev newBinaryArchiveWithDescriptor:rd error:NULL];
            if (ro) [bin_read_archives addObject:ro];
        } else {
            [fm removeItemAtPath:tmpPath error:NULL];
            fprintf(stderr, "[metal] pipeline cache move failed: %s\n",
                    e.localizedDescription.UTF8String ?: "?");
        }
    } else {
        [fm removeItemAtPath:tmpPath error:NULL];
        fprintf(stderr, "[metal] pipeline cache write failed after %.1f ms: %s\n", ms,
                e.localizedDescription.UTF8String ?: "?");
    }
    bin_write_archive = [dev newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:NULL];
    bin_pending = 0;
}
// Called when the app leaves the screen: sceneWillResignActive on iOS, applicationWillResignActive
// on the Mac. A pause there is invisible, which is the only moment this is worth paying for.
void d3d_save_pipeline_cache(void) {
    pthread_mutex_lock(&bin_lock);
    pipeline_cache_write();
    pthread_mutex_unlock(&bin_lock);
}
static Fmt fmt_map(uint32_t f) {
    Fmt r = {MTLPixelFormatInvalid, MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha), 0, 0};
#define SW(a, b, c_, d) do { r.sw = MTLTextureSwizzleChannelsMake(MTLTextureSwizzle##a, MTLTextureSwizzle##b, MTLTextureSwizzle##c_, MTLTextureSwizzle##d); r.has_sw = 1; } while (0)
    switch (f) {
    case 20: r.pf = MTLPixelFormatBGRA8Unorm; SW(Red, Green, Blue, One); break;
    case 21: r.pf = MTLPixelFormatBGRA8Unorm; break;
    case 22: r.pf = MTLPixelFormatBGRA8Unorm; SW(Red, Green, Blue, One); break;
    case 32: r.pf = MTLPixelFormatRGBA8Unorm; break;
    case 33: r.pf = MTLPixelFormatRGBA8Unorm; SW(Red, Green, Blue, One); break;
    case 23: r.pf = MTLPixelFormatB5G6R5Unorm; break;
    case 25: r.pf = MTLPixelFormatA1BGR5Unorm; break;
    case 24: r.pf = MTLPixelFormatA1BGR5Unorm; SW(Red, Green, Blue, One); break;
    case 26: r.pf = MTLPixelFormatABGR4Unorm; SW(Green, Blue, Alpha, Red); break;
    case 28: r.pf = MTLPixelFormatA8Unorm; break;
    case 50: r.pf = MTLPixelFormatR8Unorm; SW(Red, Red, Red, One); break;
    case 51: r.pf = MTLPixelFormatRG8Unorm; SW(Red, Red, Red, Green); break;
    case 60: r.pf = MTLPixelFormatRG8Snorm; SW(Red, Green, One, One); break;
    case 34: r.pf = MTLPixelFormatRG16Unorm; SW(Red, Green, One, One); break;
    case 35: r.pf = MTLPixelFormatBGR10A2Unorm; break;
    case 31: r.pf = MTLPixelFormatRGB10A2Unorm; break;
    case 36: r.pf = MTLPixelFormatRGBA16Unorm; break;
    case 111: r.pf = MTLPixelFormatR16Float; SW(Red, One, One, One); break;
    case 112: r.pf = MTLPixelFormatRG16Float; SW(Red, Green, One, One); break;
    case 113: r.pf = MTLPixelFormatRGBA16Float; break;
    case 114: r.pf = MTLPixelFormatR32Float; SW(Red, One, One, One); break;
    case 115: r.pf = MTLPixelFormatRG32Float; SW(Red, Green, One, One); break;
    case 116: r.pf = MTLPixelFormatRGBA32Float; break;
    case 80: case 70: r.pf = MTLPixelFormatDepth16Unorm; break;
    case 75: case 77: case 71: r.pf = MTLPixelFormatDepth32Float_Stencil8; break;
    default:
        // A-series GPUs before Apple9 reject BC descriptors outright (MTLTextureDescriptor
        // validateWithDevice: aborts), so transcode to hardware ASTC 4x4 (when supported)
        // or decode to uncompressed pixels.
        if (f == FCC('D', 'X', 'T', '1')) {
            r.pf = bc_ok ? MTLPixelFormatBC1_RGBA : (astc_ok ? MTLPixelFormatASTC_4x4_LDR : MTLPixelFormatRGBA8Unorm);
            r.bc = bc_ok ? 0 : 1;
        } else if (f == FCC('D', 'X', 'T', '2') || f == FCC('D', 'X', 'T', '3')) {
            r.pf = bc_ok ? MTLPixelFormatBC2_RGBA : (astc_ok ? MTLPixelFormatASTC_4x4_LDR : MTLPixelFormatRGBA8Unorm);
            r.bc = bc_ok ? 0 : 2;
        } else if (f == FCC('D', 'X', 'T', '4') || f == FCC('D', 'X', 'T', '5')) {
            r.pf = bc_ok ? MTLPixelFormatBC3_RGBA : (astc_ok ? MTLPixelFormatASTC_4x4_LDR : MTLPixelFormatRGBA8Unorm);
            r.bc = bc_ok ? 0 : 3;
        } else if (f == FCC('A', 'T', 'I', '1')) {
            r.pf = bc_ok ? MTLPixelFormatBC4_RUnorm : (astc_ok ? MTLPixelFormatASTC_4x4_LDR : MTLPixelFormatR8Unorm);
            r.bc = bc_ok ? 0 : 4;
            SW(Red, Red, Red, One);
        } else if (f == FCC('A', 'T', 'I', '2')) {
            r.pf = bc_ok ? MTLPixelFormatBC5_RGUnorm : (astc_ok ? MTLPixelFormatASTC_4x4_LDR : MTLPixelFormatRG8Unorm);
            r.bc = bc_ok ? 0 : 5;
            if (!bc_ok && astc_ok) SW(Alpha, Red, One, One); // ASTC encodes ch0 in L(Red) and ch1 in Alpha
            else SW(Green, Red, One, One);                   // ATI2 stores Y in the first block
        }
        else if (f == FCC('I', 'N', 'T', 'Z')) r.pf = MTLPixelFormatDepth32Float_Stencil8;
        else if (f == FCC('N', 'U', 'L', 'L')) r.pf = MTLPixelFormatBGRA8Unorm;
        else r.pf = MTLPixelFormatBGRA8Unorm;
    }
#undef SW
    return r;
}
static int is_depth_fmt(uint32_t f) { return f == 80 || f == 70 || f == 75 || f == 77 || f == 71 || f == FCC('I', 'N', 'T', 'Z'); }

// ---- textures ---------------------------------------------------------------------------------------
@interface HTex : NSObject
@property(nonatomic, strong) id<MTLTexture> tex, view;   // view: swizzled / for sampling
@property(nonatomic) uint32_t fmt, w, h, levels, faces, ms;
@end
@implementation HTex
@end

static HTex *make_tex(uint32_t fmt, uint32_t w, uint32_t h, uint32_t levels, uint32_t faces, uint32_t ms, int rt) {
    Fmt f = fmt_map(fmt);
    if (f.pf == MTLPixelFormatInvalid) return nil;
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.pixelFormat = f.pf; d.width = w ? w : 1; d.height = h ? h : 1; d.mipmapLevelCount = levels ? levels : 1;
    d.textureType = faces == 6 ? MTLTextureTypeCube : MTLTextureType2D;
    if (ms > 1 && faces == 1) { d.textureType = MTLTextureType2DMultisample; d.sampleCount = ms; d.mipmapLevelCount = 1; }
    d.usage = MTLTextureUsageShaderRead | (rt || is_depth_fmt(fmt) ? MTLTextureUsageRenderTarget : 0) | MTLTextureUsagePixelFormatView;
    d.storageMode = (rt || is_depth_fmt(fmt) || ms > 1) ? MTLStorageModePrivate : MTLStorageModeShared;
    HTex *t = [HTex new];
    t.tex = [dev newTextureWithDescriptor:d];
    t.fmt = fmt; t.w = w; t.h = h; t.levels = (uint32_t)d.mipmapLevelCount; t.faces = faces; t.ms = ms;
    t.view = f.has_sw && ms <= 1 ? [t.tex newTextureViewWithPixelFormat:f.pf textureType:d.textureType levels:NSMakeRange(0, t.levels)
                                                                slices:NSMakeRange(0, faces) swizzle:f.sw] : t.tex;
    return t;
}

// ---- CPU decoding of BC blocks -----------------------------------------------------------------
// Needed on GPUs that reject BC pixel formats (A-series before Apple9). Costs 4x the memory for
// DXT3/DXT5 and 8x for DXT1, which is why it is only used when the device leaves us no choice.

// The 4-colour block shared by BC1/BC2/BC3. opaque forces the 4-colour interpretation, which
// BC2 and BC3 always use because they carry alpha separately.
static void bc_color_block(const uint8_t *b, uint8_t out[16][4], int opaque) {
    uint16_t c0 = (uint16_t)(b[0] | (b[1] << 8)), c1 = (uint16_t)(b[2] | (b[3] << 8));
    uint8_t r[4], g[4], bl[4], a[4];
    r[0] = (uint8_t)(((c0 >> 11) & 31) * 255 / 31);
    g[0] = (uint8_t)(((c0 >> 5) & 63) * 255 / 63);
    bl[0] = (uint8_t)((c0 & 31) * 255 / 31);
    r[1] = (uint8_t)(((c1 >> 11) & 31) * 255 / 31);
    g[1] = (uint8_t)(((c1 >> 5) & 63) * 255 / 63);
    bl[1] = (uint8_t)((c1 & 31) * 255 / 31);
    a[0] = a[1] = a[2] = a[3] = 255;
    if (opaque || c0 > c1) {
        r[2] = (uint8_t)((2 * r[0] + r[1]) / 3);  g[2] = (uint8_t)((2 * g[0] + g[1]) / 3);  bl[2] = (uint8_t)((2 * bl[0] + bl[1]) / 3);
        r[3] = (uint8_t)((r[0] + 2 * r[1]) / 3);  g[3] = (uint8_t)((g[0] + 2 * g[1]) / 3);  bl[3] = (uint8_t)((bl[0] + 2 * bl[1]) / 3);
    } else {
        r[2] = (uint8_t)((r[0] + r[1]) / 2);  g[2] = (uint8_t)((g[0] + g[1]) / 2);  bl[2] = (uint8_t)((bl[0] + bl[1]) / 2);
        r[3] = g[3] = bl[3] = 0; a[3] = 0;                      // DXT1 index 3 is transparent black
    }
    for (int i = 0; i < 16; i++) {
        int idx = (b[4 + (i >> 2)] >> ((i & 3) * 2)) & 3;
        out[i][0] = r[idx]; out[i][1] = g[idx]; out[i][2] = bl[idx]; out[i][3] = a[idx];
    }
}

// The interpolated single-channel block: BC3's alpha, and each half of BC4/BC5.
static void bc_channel_block(const uint8_t *b, uint8_t out[16]) {
    uint8_t e0 = b[0], e1 = b[1], t[8];
    t[0] = e0; t[1] = e1;
    if (e0 > e1) {
        for (int i = 0; i < 6; i++) t[2 + i] = (uint8_t)(((6 - i) * e0 + (1 + i) * e1) / 7);
    } else {
        for (int i = 0; i < 4; i++) t[2 + i] = (uint8_t)(((4 - i) * e0 + (1 + i) * e1) / 5);
        t[6] = 0; t[7] = 255;
    }
    uint64_t bits = 0;
    for (int i = 0; i < 6; i++) bits |= (uint64_t)b[2 + i] << (8 * i);
    for (int i = 0; i < 16; i++) out[i] = t[(bits >> (3 * i)) & 7];
}

// src is block rows of `pitch` bytes; dst is tightly packed rows of `dst_pitch` bytes.
static void bc_decode_level(int bc, const uint8_t *src, uint32_t pitch, uint32_t w, uint32_t h,
                            uint8_t *dst, uint32_t dst_pitch) {
    uint32_t bw = (w + 3) / 4, bh = (h + 3) / 4;
    uint32_t blk = (bc == 1 || bc == 4) ? 8u : 16u;
    uint32_t bpp = bc == 4 ? 1u : (bc == 5 ? 2u : 4u);
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint8_t *b = src + (size_t)by * pitch + (size_t)bx * blk;
            uint8_t rgba[16][4] = {{0}}, ch0[16] = {0}, ch1[16] = {0};
            switch (bc) {
            case 1: bc_color_block(b, rgba, 0); break;
            case 2:
                bc_color_block(b + 8, rgba, 1);
                for (int i = 0; i < 16; i++) {                   // 4 bits of explicit alpha per pixel
                    uint8_t v = (uint8_t)((b[i >> 1] >> ((i & 1) * 4)) & 0xf);
                    rgba[i][3] = (uint8_t)(v * 17);
                }
                break;
            case 3:
                bc_color_block(b + 8, rgba, 1);
                bc_channel_block(b, ch0);
                for (int i = 0; i < 16; i++) rgba[i][3] = ch0[i];
                break;
            case 4: bc_channel_block(b, ch0); break;
            case 5: bc_channel_block(b, ch0); bc_channel_block(b + 8, ch1); break;
            default: break;
            }
            for (uint32_t py = 0; py < 4; py++) {
                uint32_t y = by * 4 + py;
                if (y >= h) break;
                uint8_t *dr = dst + (size_t)y * dst_pitch;
                for (uint32_t px = 0; px < 4; px++) {
                    uint32_t x = bx * 4 + px;
                    if (x >= w) break;
                    int i = (int)(py * 4 + px);
                    uint8_t *d = dr + (size_t)x * bpp;
                    if (bc == 4) { d[0] = ch0[i]; }
                    else if (bc == 5) { d[0] = ch0[i]; d[1] = ch1[i]; }
                    else { d[0] = rgba[i][0]; d[1] = rgba[i][1]; d[2] = rgba[i][2]; d[3] = rgba[i][3]; }
                }
            }
        }
    }
}

// Accessed under the existing renderer lock. replaceRegion copies the source
// before returning, so large conversions need not remain resident afterward.
static SkyrimTextureScratch texture_scratch;
static int upload_level(HTex *t, uint32_t surf, uint32_t face, uint32_t level) {
    if (t.tex.storageMode == MTLStorageModePrivate) return 1;           // GPU-written targets are not uploaded
    uint32_t w = G32(OBJ_F(surf, S_W)), h = G32(OBJ_F(surf, S_H)), pitch = G32(OBJ_F(surf, S_PITCH));
    int blk = d3d_fmt_block(t.fmt);
    uint32_t rows = blk ? (h + 3) / 4 : h;
    const uint8_t *bytes = d3d_surf_begin(surf);
    int ok = 1;  // A never-written surface has no CPU data to upload.
    if (bytes) {
        if (t.fmt == 20) {
            uint32_t dpitch = w * 4;
            uint8_t *tmp = skyrim_texture_scratch_get(&texture_scratch, (size_t)dpitch * h);
            if (!tmp) ok = 0;
            else {
                for (uint32_t y = 0; y < h; y++) {
                    const uint8_t *sr = bytes + (size_t)y * pitch;
                    uint8_t *dr = tmp + (size_t)y * dpitch;
                    for (uint32_t x = 0; x < w; x++) {
                        dr[x * 4 + 0] = sr[x * 3 + 0];
                        dr[x * 4 + 1] = sr[x * 3 + 1];
                        dr[x * 4 + 2] = sr[x * 3 + 2];
                        dr[x * 4 + 3] = 255;
                    }
                }
                [t.tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:level slice:face withBytes:tmp
                         bytesPerRow:dpitch bytesPerImage:dpitch * h];
                skyrim_texture_scratch_put(&texture_scratch, tmp);
            }
        } else if (fmt_map(t.fmt).bc) {
            int bc = fmt_map(t.fmt).bc;
            if (astc_ok) {
                uint32_t bw = (w + 3u) / 4u;
                uint32_t bh = (h + 3u) / 4u;
                uint32_t dpitch = bw * 16u;
                size_t dsize = (size_t)dpitch * bh;
                uint8_t *astc_scratch = skyrim_texture_scratch_get(&texture_scratch, dsize);
                if (!astc_scratch) ok = 0;
                else {
                    if (!astc_cache_lookup(bc, bytes, pitch, w, h, astc_scratch, dsize))
                        bc_to_astc_level(bc, bytes, pitch, w, h, astc_scratch);
                    [t.tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:level slice:face withBytes:astc_scratch
                             bytesPerRow:dpitch bytesPerImage:dsize];
                    skyrim_texture_scratch_put(&texture_scratch, astc_scratch);
                }
            } else {
                uint32_t bpp = bc == 4 ? 1u : (bc == 5 ? 2u : 4u);
                uint32_t dpitch = w * bpp;
                uint8_t *tmp = skyrim_texture_scratch_get(&texture_scratch, (size_t)dpitch * h);
                if (!tmp) ok = 0;
                else {
                    bc_decode_level(bc, bytes, pitch, w, h, tmp, dpitch);
                    [t.tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:level slice:face withBytes:tmp
                             bytesPerRow:dpitch bytesPerImage:(size_t)dpitch * h];
                    skyrim_texture_scratch_put(&texture_scratch, tmp);
                }
            }
        } else {
            [t.tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:level slice:face withBytes:bytes
                     bytesPerRow:pitch bytesPerImage:pitch * rows];
        }
    }
    d3d_surf_end();
    return ok;
}

// the host texture for a guest texture / surface object (created on first use, uploads pending dirt)
static HTex *host_tex(uint32_t o) __attribute__((ns_returns_not_retained));
static HTex *host_tex(uint32_t o) {
    if (!o) return nil;
    uint32_t kind = OBJ_KIND(o);
    if (kind == K_SURF && G32(OBJ_F(o, S_CONT))) return host_tex(G32(OBJ_F(o, S_CONT)));   // a level of a texture
    HTex *t = (__bridge HTex *)host_get(o);     // strong: the creation path below assigns new objects to it
    if (!t) {
        if (kind == K_TEX || kind == K_CUBE) {
            t = make_tex(G32(OBJ_F(o, T_FMT)), G32(OBJ_F(o, T_W)), G32(OBJ_F(o, T_H)), G32(OBJ_F(o, T_LEVELS)), G32(OBJ_F(o, T_FACES)), 1,
                         (G32(OBJ_F(o, T_USAGE)) & 3) != 0);
            if (!t) return nil;
            if (!host_set(o, t)) return nil;
            P32(OBJ_F(o, T_DIRTY), 1);
            for (uint32_t i = 0; i < t.levels * t.faces; i++) P32(OBJ_F(G32(G32(OBJ_F(o, T_SURFS)) + 4 * i), S_DIRTY), 1);
        } else if (kind == K_SURF) {
            t = make_tex(G32(OBJ_F(o, S_FMT)), G32(OBJ_F(o, S_W)), G32(OBJ_F(o, S_H)), 1, 1, G32(OBJ_F(o, S_MS)) > 1 ? G32(OBJ_F(o, S_MS)) : 1,
                         (G32(OBJ_F(o, S_USAGE)) & 3) != 0);
            if (!t) return nil;
            if (!host_set(o, t)) return nil;
            if (!(G32(OBJ_F(o, S_USAGE)) & 3)) P32(OBJ_F(o, S_DIRTY), 1);
        } else return nil;
    }
    if ((kind == K_TEX || kind == K_CUBE) && G32(OBJ_F(o, T_DIRTY))) {
        for (uint32_t f = 0; f < t.faces; f++)
            for (uint32_t l = 0; l < t.levels; l++) {
                uint32_t su = G32(G32(OBJ_F(o, T_SURFS)) + 4 * (f * t.levels + l));
                if (!G32(OBJ_F(su, S_DIRTY))) continue;
                if (!upload_level(t, su, f, l)) return nil;
                P32(OBJ_F(su, S_DIRTY), 0);
            }
        P32(OBJ_F(o, T_DIRTY), 0);
    } else if (kind == K_SURF && G32(OBJ_F(o, S_DIRTY))) {
        if (!upload_level(t, o, 0, 0)) return nil;
        P32(OBJ_F(o, S_DIRTY), 0);
    }
    return t;
}
// the specific level/face slice a surface is (for render targets that are texture levels)
static id<MTLTexture> surf_target(uint32_t s, NSUInteger *level, NSUInteger *slice) {
    *level = 0; *slice = 0;
    if (!s) return nil;
    uint32_t cont = G32(OBJ_F(s, S_CONT));
    HTex *t = host_tex(s);
    if (cont) { uint32_t lv = G32(OBJ_F(s, S_LEVEL)); *level = lv & 0xFFFF; *slice = lv >> 16; }
    return t.tex;
}

// ---- shaders & pipelines ----------------------------------------------------------------------------
// 32 rather than 16 variants: past the end of this array a variant was translated and compiled
// again on every pipeline miss that wanted it, silently, which is the same cost this file is
// trying to remove. Nothing observed needs more than a handful, so the table now covers it.
#define SHADER_VARS 32
@interface HShader : NSObject {
@public
    SMInfo info;
    int nvar;
    uint32_t var_key[SHADER_VARS];          // hash of (depth_mask, extras)
    __unsafe_unretained id<MTLFunction> var_fn[SHADER_VARS];
}
@property(nonatomic, strong) NSMutableArray *keep;    // owns the functions
@end
@implementation HShader
@end

static MTLCompileOptions *copts;
static HShader *host_shader(uint32_t o) __attribute__((ns_returns_not_retained));
static HShader *host_shader(uint32_t o) {
    __unsafe_unretained HShader *h0 = (__bridge HShader *)host_get(o);
    if (h0) return h0;
    HShader *h;
    h = [HShader new];
    char err[256];
    if (!sm_reflect((const uint32_t *)(void *)(MEM + G32(OBJ_F(o, 0))), G32(OBJ_F(o, 1)), &h->info, err, sizeof err)) {
        fprintf(stderr, "[metal] shader %#x reflect failed: %s\n", o, err);
        return nil;
    }
    h.keep = [NSMutableArray array];
    if (!host_set(o, h)) return nil;
    return h;
}
// ---- where compiling happens ------------------------------------------------------------------
// Pipelines are built synchronously on the frame's own thread so draws are never skipped waiting
// for background compilation; boot shader prewarm uses warm_post() to compile default variants
// ahead of time and updates compile_bg_ns / compile_bg_count.
static uint64_t stall_ns;                                   // compile time paid on the frame's thread
static uint64_t compile_bg_ns;                              // compile time on prewarm threads
static uint64_t compile_fg_count, compile_bg_count;         // shader source compiles, by thread

// FNV_SHADER_COLD=1: give every translated shader a unique tail comment, so Metal's on-disk
// source cache cannot serve it. This Mac has run the build around forty times and its cache is
// warm, which makes it blind to exactly the cost a freshly installed build pays on the device;
// a nonce reproduces the cold case here without touching any cache on disk. One nonce per
// process, so a variant compiled twice in a run still hits -- which is what a cold run does.
static const char *shader_cold_tag(void) {
    static char tag[48];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (getenv("FNV_SHADER_COLD"))
            snprintf(tag, sizeof tag, "\n// cold %llu\n", (unsigned long long)clock_gettime_nsec_np(CLOCK_REALTIME));
    });
    return tag;
}
static int trace_shaders;                                   // FNV_TRACE_SHADERS=1: log every compile
// Low-rate diagnostics. Main-thread CPU time distinguishes running from sleeping;
// completed command-buffer timestamps distinguish GPU work from drawable/queue waits.
// These counters never change submission order, frames in flight, or game settings.
typedef struct {
    uint64_t last_wall, last_cpu, last_thread, intervals, cpu_intervals, cpu_rejected, wall_ns, cpu_ns, max_interval_ns;
    uint64_t presents, present_ns, drawable_ns, inflight_ns, upload_peak;
} FramePerf;
static FramePerf frame_perf;
static unsigned target_fps = 60;

// Only the serialized presenter updates this state. Offscreen benchmarks and
// desktop builds retain their original 60 Hz target unless explicitly uncapped.
static void refresh_frame_target(uint64_t now, unsigned limit) {
    static int pacing_novsync = -1;
    static NSInteger thermal;
    static int low_power;
    unsigned thermal_limit = 60;
    if (pacing_novsync < 0) pacing_novsync = getenv("FNV_NOVSYNC") != NULL;
    if (!layer) limit = 60;
#if TARGET_OS_IOS && !TARGET_OS_MACCATALYST && !defined(FNV_PROBE)
    static SkyrimThermalPacing pacing;
    static int adaptive = -1;
    if (adaptive < 0) adaptive = getenv("FNV_DISABLE_THERMAL_PACING") == NULL;
    if (layer && adaptive && !pacing_novsync) {
        // Poll the OS at most once per second, but apply the UI cap every frame.
        if (!pacing.target || now < pacing.last_sample || now - pacing.last_sample >= 1000000000ull) {
            NSProcessInfo *process = NSProcessInfo.processInfo;
            thermal = process.thermalState;
            low_power = process.lowPowerModeEnabled;
            skyrim_thermal_target(&pacing, now, (int)thermal, low_power);
        }
        thermal_limit = pacing.target;
    }
#else
    (void)now;
#endif
    unsigned next = skyrim_frame_target(limit, thermal_limit, pacing_novsync);
    if (next != target_fps)
        fprintf(stderr, "[pacing] target=%u thermal=%ld low_power=%d limit=%u\n",
                next, (long)thermal, low_power, limit);
    target_fps = next;
}
static uint64_t perf_gpu_ns, perf_gpu_count, perf_gpu_unavailable, perf_last_stall;
static pthread_mutex_t perf_gpu_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t perf_thread_cpu_ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)) return 0;
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}
// The translated code records every function entry into a small per-thread ring (RT_ENTER in
// rt.h). Two things come out of it for free: how many guest functions ran during a frame, which
// separates "doing a great deal of small work" from "stuck inside one call", and the last few
// addresses, which say which call it was stuck in. symbols/skyrim/functions.tsv turns those
// into names.
#ifdef RT_CALLTRACE
extern _Thread_local uint32_t rt_ct_ring[256];
extern _Thread_local uint32_t rt_ct_pos;
#endif

// What the frame that just ended spent inside Present, kept for the slow-frame report below.
// Everything else in the interval happened in the guest: its own update, its file reads, its
// allocations -- the part this file cannot see from the inside.
static struct {
    uint64_t number, present, drawable, inflight, compile, compile_bg, upload, draws, footprint;
    uint32_t calls;          // rt_ct_pos at the end of the frame
    uint64_t thread;         // whose ring that was: Present is not always the same thread
    uint64_t faults, pageins;
    uint64_t heap_bumped, heap_zeroed;   // guest-heap totals at the end of the frame
    uint64_t thread_cpu;                 // CPU the presenting thread itself burned in this frame
    uint64_t process_cpu;                // and what every thread in the process burned
    int same_thread;                     // whether that thread also presented the previous frame
    uint64_t io_ns, io_bytes; uint32_t io_calls;   // read() in this frame, across every thread
} last_frame;
static char frame_waits[384];                      // what the presenting thread waited in, this frame

// Faults are the cheapest explanation to rule in or out. The guest owns a 4 GB mapping that is
// only backed as it is touched, so a cell load that writes into a few hundred megabytes of
// fresh address space pays a zero-fill fault per page -- at 16 KiB a page, 440 MiB is 28,000 of
// them, and that is the right order of magnitude for the hitches being chased.
// Every thread's CPU added up. Against the frame's wall time this answers the question the
// per-thread clock cannot: if the process burned almost nothing while the frame took 400 ms, then
// nobody was working and the frame is pure latency -- a wakeup that did not arrive. If it burned
// several times the wall, the workers were busy and the frame is the cost of the work.
static uint64_t perf_process_cpu_ns(void) {
    task_thread_times_info_data_t t; mach_msg_type_number_t n = TASK_THREAD_TIMES_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_THREAD_TIMES_INFO, (task_info_t)&t, &n) != KERN_SUCCESS) return 0;
    uint64_t live = ((uint64_t)t.user_time.seconds + t.system_time.seconds) * 1000000000ull
                  + ((uint64_t)t.user_time.microseconds + t.system_time.microseconds) * 1000ull;
    task_basic_info_64_data_t b; n = TASK_BASIC_INFO_64_COUNT;   // plus threads that have exited
    if (task_info(mach_task_self(), TASK_BASIC_INFO_64, (task_info_t)&b, &n) == KERN_SUCCESS)
        live += ((uint64_t)b.user_time.seconds + b.system_time.seconds) * 1000000000ull
              + ((uint64_t)b.user_time.microseconds + b.system_time.microseconds) * 1000ull;
    return live;
}

static void perf_faults(uint64_t *faults, uint64_t *pageins) {
    task_events_info_data_t ev; mach_msg_type_number_t n = TASK_EVENTS_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_EVENTS_INFO, (task_info_t)&ev, &n) == KERN_SUCCESS) {
        // faults counts every one; pageins are the ones that had to read from disk, so the
        // difference is the zero-fill kind -- new pages of the guest's own address space.
        *faults = (uint64_t)ev.faults; *pageins = (uint64_t)ev.pageins;
    } else { *faults = 0; *pageins = 0; }
}

// FNV_SLOW_FRAME_MS=<ms>: report every frame longer than this, and say where it went. A window
// average hides a hitch by definition, and max_interval_ms says one happened without saying
// what it was. The split that matters is whether the time was spent inside Present -- waiting
// for the drawable, waiting for the GPU, compiling -- or outside it, which is the guest.
static uint64_t slow_frame_ns(void) {
    static uint64_t ns = UINT64_MAX;
    if (ns == UINT64_MAX) {
        const char *e = getenv("FNV_SLOW_FRAME_MS");
        ns = e ? (uint64_t)(atof(e) * 1e6) : 0;
    }
    return ns;
}

static void perf_report_slow_frame(uint64_t interval) {
    uint64_t inside = last_frame.present;
    task_vm_info_data_t memory = {0}; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    double footprint = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&memory, &n) == KERN_SUCCESS
                           ? memory.phys_footprint / 1048576.0 : -1;
    fprintf(stderr, "[slow] frame %llu %.0f ms = present %.1f (drawable %.1f, gpu wait %.1f) compile %.1f (prewarm %.1f) "
                    "+ guest %.1f (this thread ran %.1f, every thread together %.1f) | draws %llu upload %llu KiB footprint %.0f MiB (%+.0f)\n",
            (unsigned long long)last_frame.number, interval / 1e6, inside / 1e6,
            last_frame.drawable / 1e6, last_frame.inflight / 1e6, last_frame.compile / 1e6,
            last_frame.compile_bg / 1e6,
            interval > inside ? (interval - inside) / 1e6 : 0.0, last_frame.thread_cpu / 1e6,
            last_frame.process_cpu / 1e6, (unsigned long long)last_frame.draws, (unsigned long long)(last_frame.upload / 1024),
            footprint, last_frame.footprint ? footprint - (double)last_frame.footprint : 0.0);
    last_frame.footprint = (uint64_t)footprint;
    uint64_t faults = 0, pageins = 0;
    perf_faults(&faults, &pageins);
    long long dfaults = (long long)(faults - last_frame.faults), dpage = (long long)(pageins - last_frame.pageins);
    char imports[160] = "";
    host_import_frame_report(imports, sizeof imports);
    // How much of a frame's new pages the guest heap asked for: a hitch that is the game taking
    // another 500 MB off the bump pointer is a different problem from one that is not.
    extern void gheap_counters(uint64_t *, uint64_t *, uint64_t *) __attribute__((weak));
    uint64_t bumped = 0, zeroed = 0;
    if (gheap_counters) gheap_counters(&bumped, &zeroed, NULL);
    fprintf(stderr, "[slow]   imports %s | faults %+lld (%+lld from disk, ~%.0f MiB of new pages)"
                    ", heap +%.0f MiB (zeroed %.0f)", imports,
            dfaults, dpage, (double)(dfaults - dpage) * vm_page_size / 1048576.0,
            (double)(bumped - last_frame.heap_bumped) / 1048576.0,
            (double)(zeroed - last_frame.heap_zeroed) / 1048576.0);
    last_frame.heap_bumped = bumped; last_frame.heap_zeroed = zeroed;
    last_frame.faults = faults; last_frame.pageins = pageins;
    // Time spent in read(), in any thread of the process. A frame whose wall time is three times
    // its CPU time went somewhere, and until this line existed the file system was the one place
    // it could have gone that nothing would have reported.
    if (last_frame.io_calls)
        fprintf(stderr, ", read %.1f ms over %u call(s) for %.0f KiB",
                (double)last_frame.io_ns / 1e6, last_frame.io_calls,
                (double)last_frame.io_bytes / 1024.0);
    // The frame thread was blocked rather than running: this says in what, and what the other
    // threads were inside at the same moment -- the other end of the wait.
    //
    // The figures come from frame_waits, which Present fills on EVERY frame. They used to be
    // read here, on the slow frame only, and the report resets its own deltas -- so a slow
    // frame was handed everything its thread had waited in since the previous slow frame. That
    // is how a 508 ms frame came to report 3602 ms of waiting over 6700 calls. Now a frame's
    // line is that frame's.
    extern int host_wait_threads(char *, size_t) __attribute__((weak));
    if (frame_waits[0])
        fprintf(stderr, "\n[slow]   this thread waited in: %s%s", frame_waits,
                last_frame.same_thread ? "" : "  <- another thread presented the previous frame");
    { char others[512] = "";
      if (host_wait_threads && host_wait_threads(others, sizeof others) > 0)
          fprintf(stderr, "\n[slow]   right now: %s", others); }
#ifdef RT_CALLTRACE
    // Present runs on the guest's own thread, and the ring is per thread: when the frame ended
    // on a different thread than this one starts on, the difference is meaningless rather than
    // enormous, so say so instead of printing four billion.
    uint64_t self = 0; pthread_threadid_np(NULL, &self);
    if (self == last_frame.thread) fprintf(stderr, ", guest calls %u", rt_ct_pos - last_frame.calls);
    else fprintf(stderr, ", guest calls ? (frame ended on another thread)");
    fprintf(stderr, ", last:");
    for (uint32_t i = rt_ct_pos > 6 ? rt_ct_pos - 6 : 0; i < rt_ct_pos; i++)
        fprintf(stderr, " %#x", rt_ct_ring[i & 255]);
#endif
    fprintf(stderr, "\n");
}

static void perf_add_interval(FramePerf *p, uint64_t wall, uint64_t cpu, uint64_t thread) {
    if (p->last_wall && wall >= p->last_wall) {
        uint64_t interval = wall - p->last_wall;
        p->wall_ns += interval; p->intervals++;
        if (interval > p->max_interval_ns) p->max_interval_ns = interval;
        // The one thing the report could not say: whether the guest spent the frame computing or
        // waiting. This thread's own CPU clock against the wall interval answers it -- equal means
        // it ran the whole time, far less means it was blocked or descheduled. Only meaningful
        // when the frame began and ended on this thread, which is what the thread id is checked for.
        last_frame.same_thread = (thread == p->last_thread);
        last_frame.thread_cpu = (cpu && p->last_cpu && last_frame.same_thread && cpu >= p->last_cpu)
                                    ? cpu - p->last_cpu : 0;
        { static uint64_t previous_all;
          uint64_t all = perf_process_cpu_ns();
          last_frame.process_cpu = (previous_all && all > previous_all) ? all - previous_all : 0;
          previous_all = all; }
        if (slow_frame_ns() && interval >= slow_frame_ns()) perf_report_slow_frame(interval);
        if (p->last_cpu && cpu && thread && thread == p->last_thread && cpu >= p->last_cpu && cpu - p->last_cpu <= interval + 100000) {
            p->cpu_ns += cpu - p->last_cpu; p->cpu_intervals++;
        } else p->cpu_rejected++;
    }
    p->last_wall = wall; p->last_cpu = cpu; p->last_thread = thread;
}
static void perf_reset_window(FramePerf *p) {
    uint64_t wall = p->last_wall, cpu = p->last_cpu, thread = p->last_thread;
    memset(p, 0, sizeof *p); p->last_wall = wall; p->last_cpu = cpu; p->last_thread = thread;
}
static int perf_gpu_duration(double start, double end, uint64_t *ns) {
    double duration = (end - start) * 1e9;
    if (!(start > 0) || !isfinite(duration) || duration < 0 || duration >= (double)UINT64_MAX) return 0;
    *ns = (uint64_t)duration; return 1;
}
static void perf_gpu_completed(id<MTLCommandBuffer> b) {
    uint64_t ns;
    if (b.status == MTLCommandBufferStatusError)
        fprintf(stderr, "[metal] GPU error %ld: %s\n", (long)b.error.code,
                b.error.localizedDescription.UTF8String ?: "unknown");
    int valid = b.status == MTLCommandBufferStatusCompleted && perf_gpu_duration(b.GPUStartTime, b.GPUEndTime, &ns);
    pthread_mutex_lock(&perf_gpu_lock);
    if (valid) {
        __atomic_fetch_add(&perf_gpu_ns, ns, __ATOMIC_RELAXED);
        __atomic_fetch_add(&perf_gpu_count, 1, __ATOMIC_RELEASE);
    } else __atomic_fetch_add(&perf_gpu_unavailable, 1, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&perf_gpu_lock);
}
static void perf_report(void) {
    // Keep duration and count in the same window when a completion races reporting.
    pthread_mutex_lock(&perf_gpu_lock);
    uint64_t gpu_count = __atomic_exchange_n(&perf_gpu_count, 0, __ATOMIC_ACQUIRE);
    uint64_t gpu_ns = __atomic_exchange_n(&perf_gpu_ns, 0, __ATOMIC_RELAXED);
    uint64_t unavailable = __atomic_exchange_n(&perf_gpu_unavailable, 0, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&perf_gpu_lock);
    task_vm_info_data_t memory = {0}; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    int memory_ok = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&memory, &n) == KERN_SUCCESS;
    double frames = frame_perf.presents ? (double)frame_perf.presents : 1;
    NSProcessInfo *process = NSProcessInfo.processInfo;
    fprintf(stderr, "[perf] intervals=%llu interval_ms=%.2f max_interval_ms=%.2f main_cpu_ms=%.2f cpu_intervals=%llu cpu_rejected=%llu present_ms=%.2f drawable_wait_ms=%.2f inflight_wait_ms=%.2f gpu_ms=%.2f gpu_completed=%llu gpu_unknown=%llu compile_ms_total=%.2f compile_bg_ms_total=%.2f compiles=%llu+%llu upload_peak_kib=%llu footprint_mib=%.1f thermal=%ld low_power=%d target_fps=%u\n",
        (unsigned long long)frame_perf.intervals,
        frame_perf.intervals ? frame_perf.wall_ns / (1e6 * frame_perf.intervals) : -1,
        frame_perf.max_interval_ns / 1e6,
        frame_perf.cpu_intervals ? frame_perf.cpu_ns / (1e6 * frame_perf.cpu_intervals) : -1,
        (unsigned long long)frame_perf.cpu_intervals, (unsigned long long)frame_perf.cpu_rejected,
        frame_perf.present_ns / (1e6 * frames), frame_perf.drawable_ns / (1e6 * frames), frame_perf.inflight_ns / (1e6 * frames),
        gpu_count ? gpu_ns / (1e6 * gpu_count) : -1,
        (unsigned long long)gpu_count, (unsigned long long)unavailable, (stall_ns - perf_last_stall) / 1e6,
        // compile_ms_total is what the frame's own thread paid; compile_bg_ms_total is what boot
        // shader prewarm paid. compiles is frame-thread + prewarm.
        __atomic_load_n(&compile_bg_ns, __ATOMIC_RELAXED) / 1e6,
        (unsigned long long)__atomic_load_n(&compile_fg_count, __ATOMIC_RELAXED),
        (unsigned long long)__atomic_load_n(&compile_bg_count, __ATOMIC_RELAXED),
        (unsigned long long)(frame_perf.upload_peak / 1024), memory_ok ? memory.phys_footprint / 1048576.0 : -1, (long)process.thermalState, (int)process.lowPowerModeEnabled, target_fps);
    perf_last_stall = stall_ns; perf_reset_window(&frame_perf);
}
// FNV_GPU_CAPTURE=<path.gputrace>: capture one frame with Metal's own tooling and write it
// where Xcode can open it. It records every draw with its full state, which is the right
// instrument for "which draw painted this pixel" -- but the file is only readable in Xcode's
// GPU debugger, so it is for the person at the keyboard, not for anything here.
static id<MTLCaptureScope> cap_scope;

static void gpu_capture_begin(void) {
    static int done;
    if (done) return;
    done = 1;
    const char *path = getenv("FNV_GPU_CAPTURE");
    if (!path || !*path) return;
    MTLCaptureManager *mgr = MTLCaptureManager.sharedCaptureManager;
    if (![mgr supportsDestination:MTLCaptureDestinationGPUTraceDocument]) {
        fprintf(stderr, "[capture] GPU trace documents unavailable; set METAL_CAPTURE_ENABLED=1\n");
        return;
    }
    // Capture a scope on the command queue, not the device. Capturing the device produced a
    // trace with no commands in it at all: the frame's command buffers are created and
    // committed on the queue, and a scope is what marks the boundary Metal records between.
    cap_scope = [mgr newCaptureScopeWithCommandQueue:queue];
    cap_scope.label = @"frame";
    MTLCaptureDescriptor *d = [MTLCaptureDescriptor new];
    d.captureObject = cap_scope;
    d.destination = MTLCaptureDestinationGPUTraceDocument;
    d.outputURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    NSError *e = nil;
    if (![mgr startCaptureWithDescriptor:d error:&e]) {
        fprintf(stderr, "[capture] failed: %s\n", e.localizedDescription.UTF8String);
        cap_scope = nil;
        return;
    }
    [cap_scope beginScope];
    fprintf(stderr, "[capture] capturing one frame to %s\n", path);
}
static void gpu_capture_end(void) {
    if (!cap_scope) return;
    [cap_scope endScope];
    cap_scope = nil;
    MTLCaptureManager *mgr = MTLCaptureManager.sharedCaptureManager;
    if (mgr.isCapturing) [mgr stopCapture];
    fprintf(stderr, "[capture] frame captured\n");
}

// A shader is compiled once per variant, and a variant is (depth_mask, the interpolants the
// paired pixel shader reads that this vertex shader does not write).
static uint32_t shader_var_key(const uint16_t *extra, int n_extra, uint32_t depth_mask) {
    uint32_t key = depth_mask * 2654435761u;
    for (int i = 0; i < n_extra; i++) key = (key ^ extra[i]) * 16777619u;
    return key;
}
// Both ends of the variant cache take pipe_lock now: the frame's thread only reads it, the
// pipeline threads and the prewarm write it, and an unsynchronised read here would hand a draw
// a half-published MTLFunction.
static id<MTLFunction> shader_var_find(HShader *h, uint32_t key) __attribute__((ns_returns_not_retained));
static id<MTLFunction> shader_var_find(HShader *h, uint32_t key) {
    __unsafe_unretained id<MTLFunction> f = nil;
    pthread_mutex_lock(&pipe_lock);
    for (int i = 0; i < h->nvar; i++) if (h->var_key[i] == key) { f = h->var_fn[i]; break; }
    pthread_mutex_unlock(&pipe_lock);
    return f;
}

// Translate and compile one variant. `tok` is a host copy of the guest's bytecode, so this is
// safe to run while the game carries on with its own memory; `frame_thread` only decides which
// counter the time lands in, and the whole point of the change is that it reads zero.
static id<MTLFunction> shader_compile(HShader *h, const uint32_t *tok, uint32_t ntok, SMInfo info,
                                      const uint16_t *extra, int n_extra, uint32_t key,
                                      uint32_t code, int frame_thread) {
    uint32_t depth_mask = info.depth_mask_in;
    char err[256];
    char *msl = sm_translate(tok, ntok, &info, extra, n_extra, err, sizeof err);
    if (!msl) { fprintf(stderr, "[metal] translate failed: %s\n", err); return nil; }
    // FNV_SHADER_DUMP=<dir>: write every translated shader out as it is produced, named by
    // the guest address of its bytecode. Reading what a shader actually does is the only way
    // to settle a question like "which channel does the interface write", and the renderer had
    // no way to show its own output.
    { const char *dir = getenv("FNV_SHADER_DUMP");
      if (dir && *dir) {
          char path[1024];
          // Named by the bytecode address, which is what the draw diagnostic prints, so a
          // draw can be matched to the shader that ran it without guessing.
          snprintf(path, sizeof path, "%s/%s_%08x.metal", dir, info.is_ps ? "ps" : "vs", (unsigned)code);
          FILE *fp = fopen(path, "w");
          if (fp) { fputs(msl, fp); fclose(fp); }
      } }

    NSString *source = shader_cold_tag()[0]
        ? [NSString stringWithFormat:@"%s%s", msl, shader_cold_tag()]
        : [NSString stringWithUTF8String:msl];
    free(msl);
    NSError *e = nil;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    id<MTLLibrary> lib = [dev newLibraryWithSource:source options:copts error:&e];
    uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;
    if (frame_thread) { stall_ns += dt; __atomic_fetch_add(&compile_fg_count, 1, __ATOMIC_RELAXED); }
    else { __atomic_fetch_add(&compile_bg_ns, dt, __ATOMIC_RELAXED);
           __atomic_fetch_add(&compile_bg_count, 1, __ATOMIC_RELAXED); }
    // A compile on the frame's thread is reported whatever it cost, because it is the thing that
    // should not be happening at all; the rest are reported when they are slow, or on request.
    if (frame_thread || dt > 4000000 || trace_shaders)
        fprintf(stderr, "[metal] shader compile %.1f ms on %s (%s %#x, depth_mask=%#x extra=%d)\n",
                (double)dt / 1e6, frame_thread ? "THE FRAME'S THREAD" : "a pipeline thread",
                info.is_ps ? "ps" : "vs", (unsigned)code, depth_mask, n_extra);
    if (!lib) { fprintf(stderr, "[metal] compile failed: %s\n", e.localizedDescription.UTF8String); return nil; }
    id<MTLFunction> f = [lib newFunctionWithName:info.is_ps ? @"pmain" : @"vmain"];
    if (!f) { fprintf(stderr, "[metal] shader %#x has no entry point\n", (unsigned)code); return nil; }
    pthread_mutex_lock(&pipe_lock);
    // Two pipelines can want the same variant at once. Both compile it; one publishes and the
    // other adopts the published one, so a draw never sees two functions for one key.
    __unsafe_unretained id<MTLFunction> winner = nil;
    for (int i = 0; i < h->nvar; i++) if (h->var_key[i] == key) { winner = h->var_fn[i]; break; }
    if (winner) f = winner;
    else {
        [h.keep addObject:f];
        if (h->nvar < SHADER_VARS) { h->var_key[h->nvar] = key; h->var_fn[h->nvar] = f; h->nvar++; }
        else fprintf(stderr, "[metal] shader %#x has more than %d variants; this one is not cached\n",
                     (unsigned)code, SHADER_VARS);
    }
    pthread_mutex_unlock(&pipe_lock);
    return f;
}

// The draw diagnostics are read once. They sit in setup_draw, which runs for every draw of
// every frame, and getenv walks the environment each call -- cheap on its own, ruinous there.
static int diag_draw, diag_palette, diag_decl, diag_find;
static int diag_rt;                      // FNV_RT_DIAG: 1 = one line per distinct target shape, 2 = every pass
static float find_x, find_y;
static void diag_init_once(void) {
    static int done;
    if (done) return;
    done = 1;
    diag_draw = getenv("FNV_DRAW_DIAG") != NULL;
    diag_palette = getenv("FNV_DUMP_PALETTE") != NULL;
    const char *d = getenv("FNV_DECL_DIAG");
    diag_decl = d ? atoi(d) : 0;
    { const char *r = getenv("FNV_RT_DIAG"); diag_rt = r ? (atoi(r) > 1 ? 2 : 1) : 0; }
    const char *f = getenv("FNV_FIND_DRAW");
    diag_find = f && sscanf(f, "%f,%f", &find_x, &find_y) == 2;
}

static MTLVertexFormat decl_fmt(int t) {
    switch (t) {
    case 0: return MTLVertexFormatFloat;  case 1: return MTLVertexFormatFloat2; case 2: return MTLVertexFormatFloat3; case 3: return MTLVertexFormatFloat4;
    case 4: return MTLVertexFormatUChar4Normalized_BGRA; case 5: return MTLVertexFormatUChar4; case 6: return MTLVertexFormatShort2;
    case 7: return MTLVertexFormatShort4; case 8: return MTLVertexFormatUChar4Normalized; case 9: return MTLVertexFormatShort2Normalized;
    case 10: return MTLVertexFormatShort4Normalized; case 11: return MTLVertexFormatUShort2Normalized; case 12: return MTLVertexFormatUShort4Normalized;
    case 13: return MTLVertexFormatUInt1010102Normalized; case 14: return MTLVertexFormatInt1010102Normalized;
    case 15: return MTLVertexFormatHalf2; case 16: return MTLVertexFormatHalf4;
    }
    return MTLVertexFormatInvalid;
}

// build the vertex descriptor: decl elements matched to VS input registers by (usage, index)
static MTLVertexDescriptor *vertex_desc(D3DState *s, const SMInfo *vi, uint32_t *streams_used, NSMutableString *key) {
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    *streams_used = 0;
    if (!s->decl) return nil;
    uint32_t e = G32(OBJ_F(s->decl, 0)), n = G32(OBJ_F(s->decl, 1));
    for (uint32_t i = 0; i < n; i++, e += 8) {
        uint16_t stream, off; uint8_t type, method, usage, uidx;
        memcpy(&stream, MEM + e, 2); memcpy(&off, MEM + e + 2, 2); type = MEM[e + 4]; method = MEM[e + 5]; usage = MEM[e + 6]; uidx = MEM[e + 7];
        if (stream == 0xFF) break;
        if (stream >= 16) return nil;
        (void)method;
        for (int r = 0; r < 16; r++) {
            if (vi->in_usage[r] != usage || vi->in_index[r] != uidx) continue;
            MTLVertexFormat vf = decl_fmt(type);
            // Experiment: read COLOR elements declared as D3DCOLOR (type 4) in plain byte
            // order instead of BGRA. The interface takes its colour from the vertex colour --
            // the bar shader computes it as vertexColour * cxmul + cxadd -- so if Scaleform
            // fills that element itself rather than through D3DCOLOR_ARGB, the bytes are RGBA
            // and reading them as BGRA is exactly the swap being chased.
            if (usage == 10 && type == 4 && getenv("FNV_COLOR4_RGBA"))
                vf = MTLVertexFormatUChar4Normalized;
            vd.attributes[r].format = vf; vd.attributes[r].offset = off; vd.attributes[r].bufferIndex = stream;
            *streams_used |= 1u << stream;
            [key appendFormat:@"a%d:%d:%d:%d;", r, type, off, stream];
            // FNV_DECL_DIAG=3 also dumps the first vertex's bytes for that attribute, for the
            // interface's own draws. Knowing the declared type is not enough: four floats and
            // a packed colour both satisfy "COLOR0", and only the bytes say which is really
            // there and in what order.
            if (usage == 10 && diag_decl >= 3 && s->stream[stream]) {
                static uint32_t shown3[16]; static int n3;
                uint32_t sig = (uint32_t)(r << 16 | type << 8 | (off & 255));
                int dup = 0;
                for (int i = 0; i < n3; i++) if (shown3[i] == sig) { dup = 1; break; }
                if (!dup && n3 < 16) {
                    shown3[n3++] = sig;
                    uint32_t data = G32(OBJ_F(s->stream[stream], B_DATA));
                    const uint8_t *v = MEM + data + s->stream_off[stream] + off;
                    float f[4]; memcpy(f, v, 16);
                    fprintf(stderr, "[decl] v%d type %u off %u: bytes %02x %02x %02x %02x | as floats %.3f %.3f %.3f %.3f\n",
                            r, type, off, v[0], v[1], v[2], v[3], f[0], f[1], f[2], f[3]);
                }
            }
            // FNV_DECL_DIAG=2 lists every attribute binding: register, usage, declared type.
            // Which register carries the interface's colour, and under what usage, is the
            // thing that decides whether its bytes are read as BGRA or in memory order.
            if (diag_decl >= 2) {
                static uint32_t seen2[64]; static int n2;
                uint32_t sig = (uint32_t)(r << 16 | usage << 8 | type);
                int dup = 0;
                for (int i = 0; i < n2; i++) if (seen2[i] == sig) { dup = 1; break; }
                if (!dup && n2 < 64) {
                    seen2[n2++] = sig;
                    fprintf(stderr, "[decl] v%d usage %u index %u type %u -> %s\n", r, usage, uidx, type,
                            type == 4 ? "BGRA" : type == 8 ? "bytes in order" : type == 3 ? "float4" : "other");
                }
            }
            // FNV_DECL_DIAG=1 lists every colour element the game declares, once per type.
            // D3DDECLUSAGE_COLOR is 10; its D3DDECLTYPE decides whether the bytes are read
            // as BGRA (type 4, D3DCOLOR) or RGBA (type 8, UBYTE4N), and getting that backwards
            // swaps red and blue in whatever the element tints.
            if (usage == 10 && diag_decl) {
                static uint32_t seen;
                if (type < 32 && !(seen & (1u << type))) {
                    seen |= 1u << type;
                    fprintf(stderr, "[decl] colour%u uses D3DDECLTYPE %u -> %s\n", uidx, type,
                            type == 4 ? "UChar4Normalized_BGRA" : type == 8 ? "UChar4Normalized (RGBA)" : "other");
                }
            }
        }
    }
    for (int st = 0; st < 16; st++) if (*streams_used & (1u << st)) {
        vd.layouts[st].stride = s->stream_stride[st] ? s->stream_stride[st] : 4;
        if (s->stream_freq[st] & 0x80000000u) {
            uint32_t div = s->stream_freq[st] & 0x3FFFFFFFu;
            vd.layouts[st].stepFunction = MTLVertexStepFunctionPerInstance;
            vd.layouts[st].stepRate = div ? div : 1;
        } else {
            vd.layouts[st].stepFunction = MTLVertexStepFunctionPerVertex;
        }
        [key appendFormat:@"s%d:%u:%u;", st, s->stream_stride[st], s->stream_freq[st]];
    }
    return vd;
}

static MTLBlendFactor blendf(uint32_t b) {
    switch (b) {
    case 1: return MTLBlendFactorZero; case 2: return MTLBlendFactorOne; case 3: return MTLBlendFactorSourceColor;
    case 4: return MTLBlendFactorOneMinusSourceColor; case 5: return MTLBlendFactorSourceAlpha; case 6: return MTLBlendFactorOneMinusSourceAlpha;
    case 7: return MTLBlendFactorDestinationAlpha; case 8: return MTLBlendFactorOneMinusDestinationAlpha; case 9: return MTLBlendFactorDestinationColor;
    case 10: return MTLBlendFactorOneMinusDestinationColor; case 11: return MTLBlendFactorSourceAlphaSaturated;
    case 14: return MTLBlendFactorBlendColor; case 15: return MTLBlendFactorOneMinusBlendColor;
    }
    return MTLBlendFactorOne;
}
static MTLBlendOperation blendop(uint32_t o) {
    switch (o) { case 2: return MTLBlendOperationSubtract; case 3: return MTLBlendOperationReverseSubtract; case 4: return MTLBlendOperationMin; case 5: return MTLBlendOperationMax; }
    return MTLBlendOperationAdd;
}
static MTLCompareFunction cmpf(uint32_t f) {
    switch (f) {
    case 1: return MTLCompareFunctionNever; case 2: return MTLCompareFunctionLess; case 3: return MTLCompareFunctionEqual; case 4: return MTLCompareFunctionLessEqual;
    case 5: return MTLCompareFunctionGreater; case 6: return MTLCompareFunctionNotEqual; case 7: return MTLCompareFunctionGreaterEqual;
    }
    return MTLCompareFunctionAlways;
}
static MTLStencilOperation stencilop(uint32_t o) {
    switch (o) {
    case 2: return MTLStencilOperationZero; case 3: return MTLStencilOperationReplace; case 4: return MTLStencilOperationIncrementClamp;
    case 5: return MTLStencilOperationDecrementClamp; case 6: return MTLStencilOperationInvert; case 7: return MTLStencilOperationIncrementWrap;
    case 8: return MTLStencilOperationDecrementWrap;
    }
    return MTLStencilOperationKeep;
}

// ---- render passes ----------------------------------------------------------------------------------

// FNV_RT_DIAG=1: what gets rendered INTO A TEXTURE rather than to the screen, and how much.
//
// The player's own face is the one thing Skyrim composites at run time -- it renders tint layers
// into a texture and the head samples the result -- while an NPC's face is a DDS out of the BSA.
// A black player face with correct NPC faces therefore points at exactly these passes, and the
// first question is the cheapest: does the pass happen, and does anything get drawn in it?
//
// A surface that belongs to a texture (S_CONT) is one that will be sampled later; the back buffer
// has no container, so it filters itself out. One line per distinct target shape, at most 32, so
// shadow maps and water reflections cannot drown the one that matters. The two outcomes that
// settle the question: a pass that clears to black and draws nothing is the bug itself, and a pass
// full of draws moves the hunt to whatever samples the result afterwards.
//
// FNV_RT_DIAG=2 prints a pass whenever it differs from the last pass into the SAME TEXTURE (the
// guest object, not just its shape) in what it did -- cleared, how many draws, how many encoded --
// and says how many identical passes came before it. Level 1 reports the first pass of each shape
// only, so a later pass that shares a shape with an earlier one is invisible in it (a face
// composite and a shadow cascade can both be 1024x1024), and a texture redrawn every frame would
// flood a log that prints every pass.
//
// Three numbers per pass rather than one, because a draw can be counted without being drawn:
//   issued   draws that reached this pass (the game called DrawPrimitive and it got as far as a
//            render pass; draws refused before that, such as unsupported fixed-function ones, are
//            counted by ff-skipped instead)
//   encoded  of those, the ones that reached the encoder
//   skipped  of the rest, the ones dropped because their pipeline was still compiling in the
//            background
// The first version of this printed the difference of the draw counter across the pass, which is
// wrong twice: the counter moves before anything is checked, so it counted draws that were refused,
// and a pass opened by a draw begins after that draw was counted, so the draw that opened it was
// missing from the difference unless the pass happened to end on the next pass's first draw ("0
// draws" for a pass with one, in the device log that sent the hunt here). A pass drawn once into a
// texture is never drawn again, so a draw skipped there is lost for good.
typedef struct { uint32_t cont, level, clear, issued, enc, repeats; } RtLast;
static RtLast rt_last[128]; static int rt_nlast;
static uint32_t rt_sig[32]; static int rt_sigs;
static uint64_t rt_enc0; static uint32_t rt_pass_issued;
static uint32_t rt_w, rt_h, rt_fmt, rt_lv, rt_lvs, rt_usage, rt_clear, rt_color, rt_ds, rt_cont; static int rt_live, rt_fill;
static uint64_t rt_frame;

static void rt_diag_end(void) {
    if (!rt_live) return;
    rt_live = 0;
    uint32_t issued = rt_pass_issued, enc = (uint32_t)(draws_encoded - rt_enc0);
    uint32_t repeats = 0;
    if (diag_rt > 1) {
        RtLast *l = NULL;
        for (int i = 0; i < rt_nlast; i++) if (rt_last[i].cont == rt_cont && rt_last[i].level == rt_lv) { l = &rt_last[i]; break; }
        if (!l && rt_nlast < 128) { l = &rt_last[rt_nlast++]; memset(l, 0, sizeof *l); l->cont = rt_cont; l->level = rt_lv; l->clear = 2; }
        if (l) {
            if (l->clear == rt_clear + rt_fill * 2u && l->issued == issued && l->enc == enc) { l->repeats++; return; }
            repeats = l->repeats; l->repeats = 0;
            l->clear = rt_clear + rt_fill * 2u; l->issued = issued; l->enc = enc;
        }
    }
    const char *verdict = enc ? "" : issued ? "  <- draws reached the pass and none was encoded" : "  <- nothing was drawn into it";
    fprintf(stderr, "[rt] frame %llu texture %#x: %ux%u fmt=%u level=%u/%u usage=%#x ds=%s, %s colour=%#08x, issued %u encoded %u%s",
            (unsigned long long)rt_frame, rt_cont, rt_w, rt_h, rt_fmt, rt_lv, rt_lvs, rt_usage, rt_ds ? "yes" : "no",
            rt_fill ? "ColorFill" : rt_clear ? "cleared" : "not cleared", rt_color, issued, enc, verdict);
    if (repeats) fprintf(stderr, "  (%u identical passes before this one)", repeats);
    fprintf(stderr, "\n");
}

static void end_pass(void) { if (enc) { [enc endEncoding]; enc = nil; } rt_diag_end(); }

static void ensure_cmd(void) { if (!cmd) cmd = [queue commandBuffer]; }

static void begin_pass(D3DState *s, uint32_t clear_flags, uint32_t color, float z, uint32_t stencil) {
    end_pass(); ensure_cmd();
    if (!cmd) return;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 4; i++) {
        NSUInteger lv, sl; id<MTLTexture> t = surf_target(s->rt[i], &lv, &sl);
        if (!t && s->rt[i]) return;  // do not encode a partial set of bound targets
        if (!t) continue;
        rp.colorAttachments[i].texture = t; rp.colorAttachments[i].level = lv; rp.colorAttachments[i].slice = sl;
        rp.colorAttachments[i].loadAction = (clear_flags & 1) ? MTLLoadActionClear : MTLLoadActionLoad;
        rp.colorAttachments[i].clearColor = MTLClearColorMake(((color >> 16) & 255) / 255.0, ((color >> 8) & 255) / 255.0, (color & 255) / 255.0, (color >> 24) / 255.0);
        rp.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    if (s->ds) {
        NSUInteger lv, sl; id<MTLTexture> t = surf_target(s->ds, &lv, &sl);
        if (!t) return;
        // Same guard as in setup_draw: a colour surface left bound as the depth-stencil target
        // would assert inside Metal here too, when the pass is encoded rather than when the
        // pipeline is built. The pass and the pipeline have to agree, so both skip it.
        if (t && !depth_renderable(t.pixelFormat)) t = nil;
        if (t) {
            rp.depthAttachment.texture = t; rp.depthAttachment.loadAction = (clear_flags & 2) ? MTLLoadActionClear : MTLLoadActionLoad;
            rp.depthAttachment.clearDepth = z; rp.depthAttachment.storeAction = MTLStoreActionStore;
            if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
                rp.stencilAttachment.texture = t; rp.stencilAttachment.loadAction = (clear_flags & 4) ? MTLLoadActionClear : MTLLoadActionLoad;
                rp.stencilAttachment.clearStencil = stencil; rp.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        }
    }
    if (!rp.colorAttachments[0].texture && !rp.depthAttachment.texture) return;
    enc = [cmd renderCommandEncoderWithDescriptor:rp];
    ec_reset();
    memcpy(enc_rt, s->rt, sizeof enc_rt); enc_ds = s->ds;
    if (diag_rt && s->rt[0] && OBJ_KIND(s->rt[0]) == K_SURF && G32(OBJ_F(s->rt[0], S_CONT))) {
        uint32_t w = G32(OBJ_F(s->rt[0], S_W)), h = G32(OBJ_F(s->rt[0], S_H)), fmt = G32(OBJ_F(s->rt[0], S_FMT));
        uint32_t lv = G32(OBJ_F(s->rt[0], S_LEVEL)) & 0xFFFF, cont = G32(OBJ_F(s->rt[0], S_CONT));
        uint32_t sig = w * 31u + h * 131u + fmt * 7919u + lv;
        int take = 0;
        if (diag_rt > 1) take = 1;
        else {
            int seen = 0;
            for (int i = 0; i < rt_sigs; i++) if (rt_sig[i] == sig) { seen = 1; break; }
            if (!seen && rt_sigs < 32) { rt_sig[rt_sigs++] = sig; take = 1; }
        }
        if (take) {
            rt_w = w; rt_h = h; rt_fmt = fmt; rt_lv = lv; rt_cont = cont;
            rt_lvs = G32(OBJ_F(cont, T_LEVELS)); rt_usage = G32(OBJ_F(cont, T_USAGE)); rt_ds = s->ds != 0;
            rt_clear = (clear_flags & 1) ? 1 : 0; rt_color = color; rt_fill = rt_colorfill; rt_frame = present_count;
            rt_enc0 = draws_encoded; rt_pass_issued = 0; rt_live = 1;
        }
    }
}
static void ensure_pass(D3DState *s) {
    if (enc && !memcmp(enc_rt, s->rt, sizeof enc_rt) && enc_ds == s->ds) return;
    begin_pass(s, 0, 0, 1, 0);
}

// ---- ring buffer --------------------------------------------------------------------------------------
// Return the backing buffer and offset; never overwrite data referenced by an
// earlier draw. Default Metal command buffers retain their bound resources.
static id<MTLBuffer> ring_put(const void *p, uint32_t n, uint32_t *offset) {
    uint32_t off;
    if (skyrim_upload_offset(ring_off, n, ring_capacity, &off)) {
        if (n) memcpy((uint8_t *)ring[ring_idx].contents + off, p, n);
        ring_off = off + n;
        *offset = off;
        return ring[ring_idx];
    }
    id<MTLBuffer> spill = [dev newBufferWithBytes:p length:n
                                        options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
    if (!spill) {
        fprintf(stderr, "[metal] failed to allocate upload spill (%u bytes)\n", n);
        return nil;
    }
    if (!ring_spill_bytes)
        fprintf(stderr, "[metal] upload ring full; preserving earlier draws with a spill buffer\n");
    ring_spill_bytes += n;
    *offset = 0;
    return spill;
}

// ---- draws ----------------------------------------------------------------------------------------------
// Metal command buffers retain their bound resources. Keep at most 1024
// additional sampler objects in the lookup table; when full, return an uncached
// state instead of permanently retaining every subsequent descriptor.
typedef struct { SkyrimSamplerKey key; __unsafe_unretained id<MTLSamplerState> st; } SampEnt;
static SampEnt samp_tab[1024];
static NSMutableArray *samp_keep;
static id<MTLSamplerState> sampler(D3DState *s, int i, int compare) {
    SkyrimSamplerKey k = skyrim_sampler_key(s->ss[i], compare);
    uint32_t h = skyrim_sampler_hash(&k);
    SampEnt *empty = NULL;
    for (uint32_t p = 0; p < 1024; p++) {
        SampEnt *e = &samp_tab[(h + p) & 1023];
        if (!e->st) { empty = e; break; }
        if (!memcmp(&e->key, &k, sizeof k)) return e->st;
    }
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    MTLSamplerAddressMode am[] = {MTLSamplerAddressModeRepeat, MTLSamplerAddressModeRepeat, MTLSamplerAddressModeMirrorRepeat,
                                  MTLSamplerAddressModeClampToEdge, MTLSamplerAddressModeClampToBorderColor, MTLSamplerAddressModeMirrorClampToEdge};
    d.sAddressMode = am[k.address_s]; d.tAddressMode = am[k.address_t]; d.rAddressMode = am[k.address_r];
    d.magFilter = k.mag_linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.minFilter = k.min_linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.mipFilter = k.mip == 0 ? MTLSamplerMipFilterNotMipmapped : k.mip == 1 ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear;
    d.maxAnisotropy = k.anisotropy;
    if (k.compare) d.compareFunction = MTLCompareFunctionLessEqual;
    id<MTLSamplerState> st = [dev newSamplerStateWithDescriptor:d];
    if (st && empty) {
        [samp_keep addObject:st];
        empty->key = k; empty->st = st;
    }
    return st;
}

static int prim_info(uint32_t prim, uint32_t count, MTLPrimitiveType *pt, uint32_t *nverts) {
    if (!skyrim_primitive_elements(prim, count, nverts)) return 0;
    static const MTLPrimitiveType types[] = { MTLPrimitiveTypePoint, MTLPrimitiveTypePoint,
        MTLPrimitiveTypeLine, MTLPrimitiveTypeLineStrip, MTLPrimitiveTypeTriangle,
        MTLPrimitiveTypeTriangleStrip, MTLPrimitiveTypeTriangle };
    *pt = types[prim];
    return prim == 6 ? 2 : 1;
}

// Everything a pipeline depends on, compared with memcmp.
typedef struct {
    uint32_t vs, ps, decl, depth_mask, fvf;
    uint32_t stride[16], inst_step[16];
    uint32_t rtfmt[4], rtwm[4], dsfmt, samples;
    uint32_t blend_en, src, dst, op, sep, srca, dsta, opa;
} PipeKey;
enum { PIPE_EMPTY = 0, PIPE_READY, PIPE_FAILED };
typedef struct { PipeKey k; uint32_t streams; int state;
                 __unsafe_unretained id<MTLRenderPipelineState> pso; } PipeEnt;
#define PIPE_TAB 16384
static PipeEnt *pipe_tab;
static NSMutableArray *pipe_keep;
static uint32_t pipe_count;

// ---- shader prewarm pool -----------------------------------------------------------------------
// Boot shader prewarm runs on a bounded number of worker threads so queued boot shaders cannot
// saturate GCD's global pool and starve AVFoundation's video decoder.
typedef void (^CompileJob)(void);
static NSMutableArray *warm_jobs;
static NSUInteger warm_head;
static pthread_mutex_t warm_lock = PTHREAD_MUTEX_INITIALIZER;
static int warm_pumps, warm_pump_max = 2;

static void warm_pump(void) {
    for (;;) {
        CompileJob job = nil;
        pthread_mutex_lock(&warm_lock);
        if (warm_head < warm_jobs.count) {
            job = warm_jobs[warm_head];
            // Release the queue's reference immediately; batch compact instead
            // of shifting every pending shader for each dequeue.
            warm_jobs[warm_head++] = NSNull.null;
            if (warm_head == warm_jobs.count) {
                [warm_jobs removeAllObjects];
                warm_head = 0;
            } else if (warm_head >= 256 && warm_head >= warm_jobs.count / 2) {
                [warm_jobs removeObjectsInRange:NSMakeRange(0, warm_head)];
                warm_head = 0;
            }
        } else {
            warm_pumps--;
            pthread_mutex_unlock(&warm_lock);
            return;
        }
        pthread_mutex_unlock(&warm_lock);
        @autoreleasepool { job(); }
    }
}
static void warm_post(CompileJob job) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ warm_jobs = [NSMutableArray array]; });
    pthread_mutex_lock(&warm_lock);
    [warm_jobs addObject:[job copy]];
    int start = warm_pumps < warm_pump_max;
    if (start) warm_pumps++;
    pthread_mutex_unlock(&warm_lock);
    if (start)
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ warm_pump(); });
}

static id<MTLRenderPipelineState> pipe_build(MTLRenderPipelineDescriptor *pd) __attribute__((ns_returns_not_retained));
static id<MTLRenderPipelineState> pipe_build(MTLRenderPipelineDescriptor *pd) {
    NSArray<id<MTLBinaryArchive>> *reads = nil;
    pthread_mutex_lock(&bin_lock);
    if (bin_read_archives.count) reads = [bin_read_archives copy];
    pthread_mutex_unlock(&bin_lock);

    if (reads.count) {
        pd.binaryArchives = reads;
        id<MTLRenderPipelineState> hit = [dev newRenderPipelineStateWithDescriptor:pd
                                                                           options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                                        reflection:nil
                                                                             error:nil];
        if (hit) return hit;
        pd.binaryArchives = nil;
    }

    NSError *e = nil;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
    uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;
    stall_ns += dt;
    if (dt > 2000000)
        fprintf(stderr, "[metal] pipeline build %.1f ms on THE FRAME'S THREAD\n", (double)dt / 1e6);
    if (!pso) { fprintf(stderr, "[metal] pipeline failed: %s\n", e.localizedDescription.UTF8String); return nil; }
    pthread_mutex_lock(&bin_lock);
    if (bin_write_archive && [bin_write_archive addRenderPipelineFunctionsWithDescriptor:pd error:NULL]) {
        // The write is deferred to d3d_save_pipeline_cache. bin_batch restores the old
        // every-n-pipelines behaviour, for the before and after.
        bin_pending++;
        if (bin_batch && bin_pending >= bin_batch) pipeline_cache_write();
    }
    pthread_mutex_unlock(&bin_lock);
    return pso;
}

static uint32_t *tok_copy(uint32_t addr, uint32_t ntok) {
    size_t n = (size_t)ntok * 4;
    uint32_t *p = malloc(n ? n : 4);
    if (p) memcpy(p, MEM + addr, n);
    return p;
}

typedef struct { SkyrimDepthKey key; __unsafe_unretained id<MTLDepthStencilState> st; } DssEnt;
static DssEnt dss_tab[4096];
static NSMutableArray *dss_keep;
static uint32_t last_vs_off, last_ps_off, last_vs_n, last_ps_n, last_ring_for_consts = 99;
static id<MTLBuffer> last_vs_buffer, last_ps_buffer;

// The original movie renderer uses SetFVF(XYZRHW | TEX1), null shaders and
// 24-byte screen-space vertices (EC0280). These vertices bypass vertex processing:
// https://learn.microsoft.com/en-us/windows/win32/direct3d9/mapping-fvf-codes-to-a-directx-9-declaration
// Support its single texture stage; retain explicit rejection of other fixed-function layouts.
static int screen_fvf(D3DState *s) {
    uint32_t color=s->tss[0][1], alpha=s->tss[0][4];
    return !s->vs && !s->ps && !s->decl && s->fvf==0x104 && s->stream_stride[0]>=24 &&
        s->tex[0] && OBJ_KIND(s->tex[0])==K_TEX &&
        (color==2 || (color==4 && s->tss[0][3]<=1)) && s->tss[0][2]==2 &&
        (alpha==2 || (alpha==4 && s->tss[0][6]<=1)) && s->tss[0][5]==2 &&
        s->tss[1][1]<=1;
}
static HShader *screen_shader(int pixel) {
    static HShader *stages[2];
    if(!stages[pixel]) {
        HShader *stage=[HShader new];
        stage->info.max_const=-1; stage->info.major=3;
        stage->info.samplers=pixel?1:0;
        stages[pixel]=stage;
    }
    return stages[pixel];
}
static id<MTLFunction> screen_function(int pixel) {
    static id<MTLLibrary> library;
    if(!library) {
        NSString *source=@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct In { float4 p [[attribute(0)]]; float2 uv [[attribute(1)]]; };\n"
            "struct Out { float4 p [[position]]; float2 uv; };\n"
            "struct ScreenSys { uint alpha_func; float alpha_ref; uint fog_mode,fog_enable; float4 fog_color,fog_params; uint fog_table,opaque,p1,p2; };\n"
            "vertex Out screen_v(In v [[stage_in]], constant float4 &vp [[buffer(23)]]) {\n"
            " float w=1.0/v.p.w; float2 q=(v.p.xy-vp.xy+0.5)/vp.zw;\n"
            " Out o; o.p=float4((q*float2(2,-2)+float2(-1,1))*w,v.p.z*w,w); o.uv=v.uv; return o; }\n"
            "fragment float4 screen_p(Out v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant ScreenSys &u [[buffer(3)]]) { float4 c=t.sample(s,v.uv); if(u.opaque)c.a=1; return c; }\n";
        NSError *error=nil;
        library=[dev newLibraryWithSource:source options:copts error:&error];
        if(!library)fprintf(stderr,"[metal] screen FVF shader failed: %s\n",error.localizedDescription.UTF8String);
    }
    return [library newFunctionWithName:pixel?@"screen_p":@"screen_v"];
}

static uint32_t decl_streams(D3DState *s) {
    uint32_t e = G32(OBJ_F(s->decl, 0)), n = G32(OBJ_F(s->decl, 1)), m = 0;
    for (uint32_t i = 0; i < n; i++, e += 8) { uint16_t st; memcpy(&st, MEM + e, 2); if (st == 0xFF) break; if (st < 16) m |= 1u << st; }
    return m;
}

// Metal asserts rather than returning an error when a render pipeline descriptor names a depth
// format that cannot be rendered to, so every candidate is checked before it reaches one.
static BOOL depth_renderable(MTLPixelFormat f) {
    switch (f) {
    case MTLPixelFormatDepth16Unorm:
    case MTLPixelFormatDepth32Float:
    case MTLPixelFormatDepth32Float_Stencil8:
    case MTLPixelFormatStencil8:
    case MTLPixelFormatX32_Stencil8:
        return YES;
    default:
        return NO;
    }
}

static int setup_draw(D3DState *s) {
    diag_init_once();
    int screen=screen_fvf(s);
    if ((!s->vs || !s->ps) && !screen) {
        if(ff_skipped++<8)fprintf(stderr,"[metal] unsupported fixed draw fvf=%#x stride=%u vs=%#x ps=%#x color=%u/%u/%u alpha=%u/%u/%u next=%u\n",
            s->fvf,s->stream_stride[0],s->vs,s->ps,s->tss[0][1],s->tss[0][2],s->tss[0][3],s->tss[0][4],s->tss[0][5],s->tss[0][6],s->tss[1][1]);
        return 0;
    }
    if (!s->decl && !screen) return 0;
    ensure_pass(s);
    if (!enc) return 0;
    rt_pass_issued++;                      // FNV_RT_DIAG: this draw belongs to the pass now open
    PipeKey k; memset(&k, 0, sizeof k);
    k.vs = s->vs; k.ps = s->ps; k.decl = s->decl;
    k.fvf = screen?s->fvf:0;
    for (int i = 0; i < 16; i++) {
        uint32_t t = s->tex[i];
        if (t && OBJ_KIND(t) == K_TEX && is_depth_fmt(G32(OBJ_F(t, T_FMT)))) k.depth_mask |= 1u << i;
    }
    for (int i = 0; i < 16; i++) {
        k.stride[i] = s->stream_stride[i];
        if (s->stream_freq[i] & 0x80000000u) {
            uint32_t div = s->stream_freq[i] & 0x3FFFFFFFu;
            k.inst_step[i] = div ? div : 1;
        }
    }
    for (int i = 0; i < 4; i++) {
        NSUInteger lv, sl; id<MTLTexture> t = surf_target(s->rt[i], &lv, &sl);
        if (!t) continue;
        k.rtfmt[i] = (uint32_t)t.pixelFormat; k.samples = (uint32_t)t.sampleCount;
        k.rtwm[i] = i == 0 ? s->rs[168] : s->rs[189 + i];
    }
    if (s->ds) {
        NSUInteger lv, sl; id<MTLTexture> t = surf_target(s->ds, &lv, &sl);
        if (t && depth_renderable(t.pixelFormat)) { k.dsfmt = (uint32_t)t.pixelFormat; k.samples = (uint32_t)t.sampleCount; }
        else if (t) {
            // The guest can leave a colour surface bound as the depth-stencil target. Skyrim's
            // movie player does exactly that while the intro videos play: it draws through
            // DrawPrimitiveUP with s->ds still pointing at a BGRA surface. Metal does not
            // return an error for an impossible depth format -- it asserts inside
            // newRenderPipelineStateWithDescriptor and takes the process down -- so it has to
            // be caught here. A format that cannot be a depth buffer means there is no depth
            // buffer, which is what the movie wants anyway.
            static MTLPixelFormat warned = MTLPixelFormatInvalid;
            if (t.pixelFormat != warned) {
                warned = t.pixelFormat;
                fprintf(stderr, "[metal] depth-stencil surface has colour format %u; drawing without depth\n",
                        (unsigned)t.pixelFormat);
            }
        }
    }
    if (s->rs[27]) { k.blend_en = 1; k.src = s->rs[19]; k.dst = s->rs[20]; k.op = s->rs[171];
        if (s->rs[206]) { k.sep = 1; k.srca = s->rs[207]; k.dsta = s->rs[208]; k.opa = s->rs[209]; } }

    // FNV_DRAW_DIAG=1: one line per distinct (texture format, blend) pair among blended,
    // textured draws. The interface is drawn that way, so its texture formats show up here
    // without having to identify individual draw calls.
    // Only draws that actually run a pixel shader: a fixed-function draw leaves whatever
    // constants the previous draw set, and reporting those invites matching a colour to a
    // draw that never used it.
    if (diag_draw && k.blend_en && s->ps && s->tex[0] && OBJ_KIND(s->tex[0]) == K_TEX) {
        uint32_t tf = G32(OBJ_F(s->tex[0], T_FMT));
        static uint32_t seen[32]; static int nseen;
        int found = 0;
        for (int i = 0; i < nseen; i++) if (seen[i] == tf) { found = 1; break; }
        if (!found && nseen < 32) {
            seen[nseen++] = tf;
            char fcc[5] = {0};
            if (tf > 0x20202020) { fcc[0]=(char)(tf&255); fcc[1]=(char)((tf>>8)&255); fcc[2]=(char)((tf>>16)&255); fcc[3]=(char)((tf>>24)&255); }
            fprintf(stderr, "[draw] blended texture format %u%s%s\n", tf, fcc[0] ? " = " : "", fcc);
        }
        // The tint itself. If the interface colours its artwork through a pixel shader
        // constant, the value sits here before the renderer touches it: a constant that is
        // already red-for-blue means the swap happened upstream, in the guest's own data, and
        // one that is correct means it happens downstream, in this renderer.
        // FNV_DUMP_PALETTE=1: the interface's bars take their colour from a 256x1 gradient
        // strip, not from the vertex colour -- so what matters is what is in that strip. Print
        // a few of its pixels, once per distinct texture.
        if (diag_palette && s->tex[0] && OBJ_KIND(s->tex[0]) == K_TEX) {
            __unsafe_unretained HTex *ht = host_tex(s->tex[0]);
            id<MTLTexture> mt = ht ? ht.tex : nil;
            if (!mt && ht) mt = ht.view;
            // Anything short and wide: the gradient strip the bars sample is one row, but its
            // width is not something to assume. Private-storage textures cannot be read back,
            // so those are reported by shape alone rather than skipped silently.
            if (mt && mt.height <= 4) {
                static void *seenp[16]; static int np;
                int dupp = 0;
                for (int i = 0; i < np; i++) if (seenp[i] == (__bridge void *)mt) { dupp = 1; break; }
                if (!dupp && np < 16) {
                    seenp[np++] = (__bridge void *)mt;
                    fprintf(stderr, "[palette] %ux%u guest format %u -> metal %u\n",
                            (unsigned)mt.width, (unsigned)mt.height,
                            (unsigned)G32(OBJ_F(s->tex[0], T_FMT)), (unsigned)mt.pixelFormat);
                    if (mt.storageMode != MTLStorageModePrivate && mt.width <= 1024) {
                        size_t bpr = mt.width * 4;
                        uint8_t *row = malloc(bpr);
                        [mt getBytes:row bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, mt.width, 1) mipmapLevel:0];
                        for (unsigned i = mt.width / 8; i < mt.width; i += mt.width / 4)
                            fprintf(stderr, "[palette]   [%3u] %02x %02x %02x %02x\n",
                                    i, row[i*4], row[i*4+1], row[i*4+2], row[i*4+3]);
                        free(row);
                    }
                }
            }
        }

        // Which draw lands where. Identifying the interface's draws by what they bind has
        // misattributed state four times over -- the first blended draw, the first masked one,
        // the first with a shader -- because the interface is dozens of draws a frame that all
        // look alike from the outside. Position does not lie: the vertex shader's first four
        // constants are its transform, so applying them to the first vertex says where on
        // screen this draw puts its first corner, and the bar's own corner is known.
        if (diag_find && s->vs && s->stream[0]) {
            {
                const float want_x = find_x, want_y = find_y;
                uint32_t vdata = G32(OBJ_F(s->stream[0], B_DATA));
                float v[4] = {0, 0, 0, 1};
                memcpy(v, MEM + vdata + s->stream_off[0], 16);
                const float (*m)[4] = s->vsc;
                float cx = v[0]*m[0][0] + v[1]*m[0][1] + v[2]*m[0][2] + v[3]*m[0][3];
                float cy = v[0]*m[1][0] + v[1]*m[1][1] + v[2]*m[1][2] + v[3]*m[1][3];
                float cw = v[0]*m[3][0] + v[1]*m[3][1] + v[2]*m[3][2] + v[3]*m[3][3];
                if (cw > 0.0001f) {
                    float sx = (cx / cw * 0.5f + 0.5f), sy = (0.5f - cy / cw * 0.5f);
                    if (fabsf(sx - want_x) < 0.06f && fabsf(sy - want_y) < 0.04f)
                    {
                        // One line per draw in the window, deduplicated by the colour it
                        // carries rather than by its shader: the bar's frame and its coloured
                        // fill are the same shader at nearly the same place, so every filter
                        // tried so far showed the frame and hid the fill.
                        uint32_t cbytes = 0; int ctype = -1;
                        if (s->decl) {
                            uint32_t de = G32(OBJ_F(s->decl, 0)), dn = G32(OBJ_F(s->decl, 1));
                            for (uint32_t di = 0; di < dn; di++, de += 8) {
                                uint16_t dstream, doff; uint8_t dtype, dusage;
                                memcpy(&dstream, MEM + de, 2); memcpy(&doff, MEM + de + 2, 2);
                                dtype = MEM[de + 4]; dusage = MEM[de + 6];
                                if (dstream == 0xFF) break;
                                if (dusage != 10 || !s->stream[dstream]) continue;
                                memcpy(&cbytes, MEM + G32(OBJ_F(s->stream[dstream], B_DATA))
                                                + s->stream_off[dstream] + doff, 4);
                                ctype = dtype;
                            }
                        }
                        static uint32_t seenc[32]; static int nc;
                        int dupc = 0;
                        for (int i = 0; i < nc; i++) if (seenc[i] == cbytes) { dupc = 1; break; }
                        if (!dupc && nc < 32) {
                            seenc[nc++] = cbytes;
                            fprintf(stderr, "[find] %.3f,%.3f ps %#x tex %u  colour type %d bytes %02x %02x %02x %02x  cxmul %.2f %.2f %.2f  cxadd %.2f %.2f %.2f\n",
                                    sx, sy, (unsigned)G32(OBJ_F(s->ps, 0)), tf, ctype,
                                    cbytes & 255, (cbytes >> 8) & 255, (cbytes >> 16) & 255, (cbytes >> 24) & 255,
                                    s->psc[2][0], s->psc[2][1], s->psc[2][2],
                                    s->psc[3][0], s->psc[3][1], s->psc[3][2]);
                        }
                    }
                }
            }
        }

        const float (*pc)[4] = s->psc;   // psc is [224][4]: index by register, then channel
        // The interface's bars are an A8 mask (format 28) with a white vertex colour, so their
        // colour is entirely the Scaleform colour transform in c2 and c3. Print those in full
        // for exactly that draw, with no de-duplication: the earlier pass hid them because the
        // same values had already appeared on an unrelated draw.
        if (tf == 28) {
            // One line per distinct colour transform, not per draw: the interface redraws the
            // same bar every frame, and the first draw of the frame is some other white part
            // of it. What matters is every transform that reaches a masked element.
            static float seenm[24][8]; static int nm;
            const float *m = pc[2], *a = pc[3];           // c2 multiply, c3 add
            int dup = 0;
            for (int i = 0; i < nm; i++)
                if (!memcmp(seenm[i], m, 16) && !memcmp(seenm[i] + 4, a, 16)) { dup = 1; break; }
            if (!dup && nm < 24) {
                memcpy(seenm[nm], m, 16); memcpy(seenm[nm] + 4, a, 16); nm++;
                fprintf(stderr, "[bar] multiply %.3f %.3f %.3f  add %.3f %.3f %.3f\n",
                        m[0], m[1], m[2], a[0], a[1], a[2]);
            }
        }
        for (int ci = 0; ci < 4; ci++) {
            float r0 = pc[ci][0], g0 = pc[ci][1], b0 = pc[ci][2];
            if (r0 == g0 && g0 == b0) continue;                  // greyscale: not a tint
            if (r0 < 0 || r0 > 1 || g0 < 0 || g0 > 1 || b0 < 0 || b0 > 1) continue;
            static float shown[8][3]; static int nshown;
            int dup = 0;
            for (int i = 0; i < nshown; i++)
                if (shown[i][0] == r0 && shown[i][1] == g0 && shown[i][2] == b0) { dup = 1; break; }
            if (dup || nshown >= 8) continue;
            shown[nshown][0] = r0; shown[nshown][1] = g0; shown[nshown][2] = b0; nshown++;
            fprintf(stderr, "[draw] vs %#x ps %#x c%d = %.3f %.3f %.3f  (texture %u, target %u)\n",
                    s->vs ? (unsigned)G32(OBJ_F(s->vs, 0)) : 0u,
                    (unsigned)G32(OBJ_F(s->ps, 0)), ci, r0, g0, b0, tf, k.rtfmt[0]);
        }
    }

    uint32_t h = 2166136261u; const uint32_t *kw = (const uint32_t *)&k;
    for (size_t i = 0; i < sizeof k / 4; i++) h = (h ^ kw[i]) * 16777619u;
    PipeEnt *pe = NULL;
    for (uint32_t p = 0; p < PIPE_TAB; p++) {
        PipeEnt *e = &pipe_tab[(h + p) & (PIPE_TAB - 1)];
        if (!e->state) { pe = e; break; }
        if (!memcmp(&e->k, &k, sizeof k)) { pe = e; break; }
    }
    if (!pe) return 0;
    if (pe->state == PIPE_FAILED) return 0;         // tried once, and it could not be built
    __unsafe_unretained HShader *vs = screen ? screen_shader(0) : host_shader(s->vs);
    __unsafe_unretained HShader *ps = screen ? screen_shader(1) : host_shader(s->ps);
    if (!vs || !ps) return 0;
    if (pe->state == PIPE_EMPTY) {
        // Miss: compile any missing shader variant and build the pipeline synchronously now.
        uint16_t extra[16]; int ne = 0;
        for (int i = 0; i < ps->info.n_io; i++) {
            int found = 0;
            for (int j = 0; j < vs->info.n_io; j++) if (vs->info.io_keys[j] == ps->info.io_keys[i]) found = 1;
            if (!found && ne < 16) extra[ne++] = ps->info.io_keys[i];
        }
        uint32_t vkey = shader_var_key(extra, ne, 0), pkey = shader_var_key(NULL, 0, k.depth_mask);
        id<MTLFunction> vf = screen ? screen_function(0) : shader_var_find(vs, vkey);
        id<MTLFunction> pf = screen ? screen_function(1) : shader_var_find(ps, pkey);
        if (screen && (!vf || !pf)) return 0;        // its own inline library failed to compile
        NSMutableString *unused = [NSMutableString string];
        uint32_t streams;
        SMInfo vi = vs->info;
        MTLVertexDescriptor *vd;
        if(screen) {
            vd=[MTLVertexDescriptor vertexDescriptor]; streams=1;
            vd.attributes[0].format=MTLVertexFormatFloat4; vd.attributes[0].offset=0; vd.attributes[0].bufferIndex=0;
            vd.attributes[1].format=MTLVertexFormatFloat2; vd.attributes[1].offset=16; vd.attributes[1].bufferIndex=0;
            vd.layouts[0].stride=s->stream_stride[0];
        } else vd = vertex_desc(s, &vi, &streams, unused);
        if (!vd) return 0;
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexDescriptor = vd;
        for (int i = 0; i < 4; i++) {
            if (!k.rtfmt[i]) continue;
            pd.colorAttachments[i].pixelFormat = (MTLPixelFormat)k.rtfmt[i];
            uint32_t wm = k.rtwm[i];
            pd.colorAttachments[i].writeMask = (wm & 1 ? MTLColorWriteMaskRed : 0) | (wm & 2 ? MTLColorWriteMaskGreen : 0) | (wm & 4 ? MTLColorWriteMaskBlue : 0) | (wm & 8 ? MTLColorWriteMaskAlpha : 0);
            if (k.blend_en) {
                pd.colorAttachments[i].blendingEnabled = YES;
                pd.colorAttachments[i].sourceRGBBlendFactor = blendf(k.src); pd.colorAttachments[i].destinationRGBBlendFactor = blendf(k.dst);
                pd.colorAttachments[i].rgbBlendOperation = blendop(k.op);
                pd.colorAttachments[i].sourceAlphaBlendFactor = blendf(k.sep ? k.srca : k.src);
                pd.colorAttachments[i].destinationAlphaBlendFactor = blendf(k.sep ? k.dsta : k.dst);
                pd.colorAttachments[i].alphaBlendOperation = blendop(k.sep ? k.opa : k.op);
            }
        }
        if (k.dsfmt) { pd.depthAttachmentPixelFormat = (MTLPixelFormat)k.dsfmt; if (k.dsfmt == MTLPixelFormatDepth32Float_Stencil8) pd.stencilAttachmentPixelFormat = (MTLPixelFormat)k.dsfmt; }
        pd.rasterSampleCount = k.samples ? k.samples : 1;
        pe->k = k; pe->streams = streams;

        if (!screen) {
            if (!vf) {
                uint32_t vc = G32(OBJ_F(s->vs, 0)), vn = G32(OBJ_F(s->vs, 1));
                SMInfo vinfo = vs->info; vinfo.depth_mask_in = 0;
                vf = shader_compile(vs, (const uint32_t *)(void *)(MEM + vc), vn, vinfo, ne ? extra : NULL, ne, vkey, vc, 1);
            }
            if (!pf) {
                uint32_t pc = G32(OBJ_F(s->ps, 0)), pn = G32(OBJ_F(s->ps, 1));
                SMInfo pinfo = ps->info; pinfo.depth_mask_in = k.depth_mask;
                pf = shader_compile(ps, (const uint32_t *)(void *)(MEM + pc), pn, pinfo, NULL, 0, pkey, pc, 1);
            }
        }
        if (!vf || !pf) { pe->state = PIPE_FAILED; return 0; }
        pd.vertexFunction = vf; pd.fragmentFunction = pf;
        id<MTLRenderPipelineState> pso = pipe_build(pd);
        if (!pso) { pe->state = PIPE_FAILED; return 0; }
        [pipe_keep addObject:pso];
        pe->pso = pso;
        pe->state = PIPE_READY;
        pipe_count++;
        if(screen)fprintf(stderr,"[metal] screen FVF pipeline ready fvf=%#x stride=%u\n",s->fvf,s->stream_stride[0]);
    }
    if (!pe->pso) return 0;
    if (ec.pso != pe->pso) { [enc setRenderPipelineState:pe->pso]; ec.pso = pe->pso; }

    // depth / stencil
    SkyrimDepthKey dkey = skyrim_depth_key(s->rs);
    uint32_t dhash = skyrim_depth_hash(&dkey);
    id<MTLDepthStencilState> ds = nil;
    DssEnt *empty = NULL;
    for (uint32_t p = 0; p < 4096; p++) {
        DssEnt *e = &dss_tab[(dhash + p) & 4095];
        if (!e->st) { empty = e; break; }
        if (!memcmp(&e->key, &dkey, sizeof dkey)) { ds = e->st; break; }
    }
    if (!ds) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = dkey.depth_enabled ? cmpf(dkey.depth_func) : MTLCompareFunctionAlways;
        dd.depthWriteEnabled = dkey.depth_write;
        if (dkey.stencil_enabled) {
            MTLStencilDescriptor *sd = [MTLStencilDescriptor new];
            sd.stencilCompareFunction = cmpf(dkey.stencil_func);
            sd.stencilFailureOperation = stencilop(dkey.stencil_fail);
            sd.depthFailureOperation = stencilop(dkey.depth_fail);
            sd.depthStencilPassOperation = stencilop(dkey.stencil_pass);
            sd.readMask = dkey.read_mask; sd.writeMask = dkey.write_mask;
            dd.frontFaceStencil = sd; dd.backFaceStencil = sd;
        }
        ds = [dev newDepthStencilStateWithDescriptor:dd];
        if (!ds) return 0;
        if (empty) {
            [dss_keep addObject:ds];
            empty->key = dkey; empty->st = ds;
        }
    }
    if (ec.dss != ds) { [enc setDepthStencilState:ds]; ec.dss = ds; }
    uint32_t cull = s->rs[22] == 2 ? MTLCullModeFront : s->rs[22] == 3 ? MTLCullModeBack : MTLCullModeNone;
    uint32_t fill = s->rs[8] == 2 ? MTLTriangleFillModeLines : MTLTriangleFillModeFill;
    float bias, slope; memcpy(&bias, &s->rs[195], 4); memcpy(&slope, &s->rs[175], 4);
    float vpz0, vpz1; memcpy(&vpz0, &s->viewport[4], 4); memcpy(&vpz1, &s->viewport[5], 4);
    MTLViewport vp = {s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3], vpz0, vpz1};
    if (!ec.fixed_valid) [enc setFrontFacingWinding:MTLWindingClockwise];
    if (!ec.fixed_valid || ec.sref != s->rs[57]) { [enc setStencilReferenceValue:s->rs[57]]; ec.sref = s->rs[57]; }
    if (!ec.fixed_valid || ec.cull != cull) { [enc setCullMode:(MTLCullMode)cull]; ec.cull = cull; }
    if (!ec.fixed_valid || ec.fill != fill) { [enc setTriangleFillMode:(MTLTriangleFillMode)fill]; ec.fill = fill; }
    if (!ec.fixed_valid || ec.bias != bias || ec.slope != slope) { [enc setDepthBias:bias * 16777216.0f slopeScale:slope clamp:0]; ec.bias = bias; ec.slope = slope; }
    if (!ec.fixed_valid || memcmp(&ec.vp, &vp, sizeof vp)) { [enc setViewport:vp]; ec.vp = vp; }
    NSUInteger lv, sl; id<MTLTexture> rt0 = surf_target(s->rt[0], &lv, &sl);
    NSUInteger tw = rt0 ? MAX(1, rt0.width >> lv) : s->width, th = rt0 ? MAX(1, rt0.height >> lv) : s->height;
    MTLScissorRect sc = {0, 0, tw, th};
    if (s->rs[174]) {
        int x0 = (int)s->scissor[0], y0 = (int)s->scissor[1], x1 = (int)s->scissor[2], y1 = (int)s->scissor[3];
        x0 = MAX(0, MIN(x0, (int)tw)); x1 = MAX(x0, MIN(x1, (int)tw)); y0 = MAX(0, MIN(y0, (int)th)); y1 = MAX(y0, MIN(y1, (int)th));
        sc = (MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)};
    }
    if (!ec.fixed_valid || memcmp(&ec.sc, &sc, sizeof sc)) { [enc setScissorRect:sc]; ec.sc = sc; }
    uint32_t bc = s->rs[193];
    if (!ec.fixed_valid || ec.bc != bc) {
        [enc setBlendColorRed:((bc >> 16) & 255) / 255.0f green:((bc >> 8) & 255) / 255.0f blue:(bc & 255) / 255.0f alpha:(bc >> 24) / 255.0f];
        ec.bc = bc;
    }
    ec.fixed_valid = 1;

    // constants: re-upload only what changed since the last draw in this frame's ring
    // only the registers the bound shaders read (max_const from reflection); re-upload when the game
    // changed constants, the ring rotated, or this shader reads past what the last upload covered
    uint32_t vn = (uint32_t)(vs->info.max_const + 1), pn = (uint32_t)(ps->info.max_const + 1);
    if (vn > 256) vn = 256;
    if (pn > 224) pn = 224;
    if (s->vsc_dirty || last_ring_for_consts != ring_idx || vn > last_vs_n) {
        last_vs_buffer = ring_put(s->vsc, (vn ? vn : 1) * 16, &last_vs_off);
        if (!last_vs_buffer) { s->vsc_dirty = 1; return 0; }
        last_vs_n = vn; s->vsc_dirty = 0;
    }
    if (s->psc_dirty || last_ring_for_consts != ring_idx || pn > last_ps_n) {
        last_ps_buffer = ring_put(s->psc, (pn ? pn : 1) * 16, &last_ps_off);
        if (!last_ps_buffer) { s->psc_dirty = 1; return 0; }
        last_ps_n = pn; s->psc_dirty = 0;
    }
    last_ring_for_consts = ring_idx;
    ec_vbuf(last_vs_buffer, last_vs_off, 20);
    ec_vbytes(s->vsi, sizeof s->vsi, 21);
    ec_vbytes(s->vsb, sizeof s->vsb, 22);
    float vsys[4] = {s->viewport[2] ? 1.0f / (float)s->viewport[2] : 0, s->viewport[3] ? -1.0f / (float)s->viewport[3] : 0, 0, 0};
    if(screen)for(unsigned i=0;i<4;i++)vsys[i]=(float)s->viewport[i];
    ec_vbytes(vsys, sizeof vsys, 23);
    ec_fbuf(last_ps_buffer, last_ps_off, 0);
    ec_fbytes(s->psi, sizeof s->psi, 1);
    ec_fbytes(s->psb, sizeof s->psb, 2);
    struct { uint32_t alpha_func; float alpha_ref; uint32_t fog_mode, fog_enable; float fog_color[4]; float fog_params[4]; uint32_t fog_table, p0, p1, p2; } psys;
    psys.alpha_func = s->rs[15] ? s->rs[25] : 8; psys.alpha_ref = (float)(s->rs[24] & 255) / 255.0f;
    psys.fog_enable = s->rs[28] && ps->info.major < 3; psys.fog_table = s->rs[35] != 0; psys.fog_mode = s->rs[35] ? s->rs[35] : s->rs[140];
    uint32_t fc = s->rs[34];
    psys.fog_color[0] = ((fc >> 16) & 255) / 255.0f; psys.fog_color[1] = ((fc >> 8) & 255) / 255.0f; psys.fog_color[2] = (fc & 255) / 255.0f; psys.fog_color[3] = 1;
    memcpy(&psys.fog_params[0], &s->rs[36], 4); memcpy(&psys.fog_params[1], &s->rs[37], 4); memcpy(&psys.fog_params[2], &s->rs[38], 4); psys.fog_params[3] = 0;
    // XRGB has no alpha channel. The paravirtual GPU samples its unused byte
    // despite an alpha-one texture view; enforce the D3D format in this shader.
    psys.p0 = screen && (G32(OBJ_F(s->tex[0],T_FMT))==22 || G32(OBJ_F(s->tex[0],T_FMT))==33);
    psys.p1 = psys.p2 = 0;
    _Static_assert(sizeof psys <= 256, "psys");
    ec_fbytes(&psys, sizeof psys, 3);

    static id<MTLTexture> dummy_tex, dummy_dtex;
    for (int i = 0; i < 16; i++) {
        if (!(ps->info.samplers & (1u << i))) continue;
        __unsafe_unretained HTex *t = host_tex(s->tex[i]);
        id<MTLTexture> tv = nil;
        if (t) {
            tv = (k.depth_mask >> i) & 1 ? t.tex : t.view;
        } else if ((k.depth_mask >> i) & 1) {
            if (!dummy_dtex) {
                MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:1 height:1 mipmapped:NO];
                dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                dd.storageMode = MTLStorageModePrivate;
                dummy_dtex = [dev newTextureWithDescriptor:dd];
            }
            tv = dummy_dtex;
        } else {
            if (!dummy_tex) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:1 height:1 mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead;
                td.storageMode = MTLStorageModeShared;
                dummy_tex = [dev newTextureWithDescriptor:td];
                uint32_t black = 0xFF000000u;
                [dummy_tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&black bytesPerRow:4];
            }
            tv = dummy_tex;
        }
        if (!tv) return 0;
        if (ec.ftex[i] != tv) { [enc setFragmentTexture:tv atIndex:i]; ec.ftex[i] = tv; }
        id<MTLSamplerState> sm = sampler(s, i, 0);
        if (ec.fsamp[i] != sm) { [enc setFragmentSamplerState:sm atIndex:i]; ec.fsamp[i] = sm; }
    }
    for (int i = 0; i < 4; i++) {
        if (!(vs->info.samplers & (1u << i))) continue;
        __unsafe_unretained HTex *t = host_tex(s->tex[16 + i]);
        if (s->tex[16 + i] && !t.view) return 0;
        if (t) {
            if (ec.vtex[i] != t.view) { [enc setVertexTexture:t.view atIndex:i]; ec.vtex[i] = t.view; }
            id<MTLSamplerState> sm = sampler(s, 16 + i, 0);
            if (ec.vsamp[i] != sm) { [enc setVertexSamplerState:sm atIndex:i]; ec.vsamp[i] = sm; }
        }
    }
    return (int)pe->streams | 0x10000;
}

// A static buffer's GPU copy, or nil when it must go through the ring (dynamic / keeps changing).
#define BUF_STREAMING 8u                                     // uploads after which a buffer counts as streaming
static id<MTLBuffer> static_buf(uint32_t b) __attribute__((ns_returns_not_retained));
static id<MTLBuffer> static_buf(uint32_t b) {
    uint32_t ups = G32(OBJ_F(b, B_UPS));
    if ((G32(OBJ_F(b, B_USAGE)) & 0x200) || ups >= BUF_STREAMING) {
        if (host_get(b)) {
            memset(ec.vbuf, 0, sizeof ec.vbuf);
            host_drop(b);
        }
        return nil;
    }
    __unsafe_unretained id<MTLBuffer> h = (__bridge id<MTLBuffer>)host_get(b);
    if (h && !G32(OBJ_F(b, B_DIRTY))) return h;
    uint32_t len = G32(OBJ_F(b, B_LEN));
    if (!len) return nil;
    if (ups + 1 >= BUF_STREAMING) {
        // This buffer now uploads through the ring. Its old static copy is no
        // longer useful; submitted Metal commands retain it until completion.
        P32(OBJ_F(b, B_UPS), BUF_STREAMING);
        memset(ec.vbuf, 0, sizeof ec.vbuf);
        host_drop(b);
        return nil;
    }
    id<MTLBuffer> m = [dev newBufferWithBytes:MEM + G32(OBJ_F(b, B_DATA)) length:len options:MTLResourceStorageModeShared];
    if (!m) return nil;  // leave dirty state intact so a later draw can retry
    if (!host_set(b, m)) return nil;
    P32(OBJ_F(b, B_DIRTY), 0); P32(OBJ_F(b, B_UPS), ups + 1);
    return m;
}

static int bind_streams(D3DState *s, uint32_t streams, uint32_t first_vertex, uint32_t nverts, uint32_t inst_count) {
    for (int st = 0; st < 16; st++) {
        if (!(streams & (1u << st))) continue;
        uint32_t b = s->stream[st];
        if (!b) return 0;
        uint32_t stride = s->stream_stride[st], len = G32(OBJ_F(b, B_LEN)), data = G32(OBJ_F(b, B_DATA));
        uint64_t start = s->stream_off[st], entries = nverts;
        if (s->stream_freq[st] & 0x80000000u) {
            uint32_t div = s->stream_freq[st] & 0x3FFFFFFFu;
            uint32_t rate = div ? div : 1;
            entries = ((uint64_t)inst_count + rate - 1) / rate;
        } else {
            start += (uint64_t)first_vertex * stride;
        }
        if (start >= len || !skyrim_guest_span(data, len, 1)) return 0;
        uint64_t bytes = entries * stride + 64;
        uint32_t n = bytes > len - start ? (uint32_t)(len - start) : (uint32_t)bytes;
        __unsafe_unretained id<MTLBuffer> sb = (start & 3) ? nil : static_buf(b);
        if (sb) { ec_vbuf(sb, start, st); continue; }
        uint32_t off;
        id<MTLBuffer> upload = ring_put(MEM + data + start, n, &off);
        if (!upload) return 0;
        ec_vbuf(upload, off, st);
    }
    return 1;
}

static int draw_fan(uint32_t count, const uint8_t *src, unsigned size, uint32_t instances, uint32_t min_index) {
    uint32_t bytes = count * 12; // checked by skyrim_primitive_elements
    uint32_t *ix = malloc(bytes);
    if (!ix) return 0;
    skyrim_expand_fan(ix, src, size, count);
    uint32_t off;
    id<MTLBuffer> indices = ring_put(ix, bytes, &off);
    free(ix);
    if (!indices) return 0;
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:count * 3 indexType:MTLIndexTypeUInt32
         indexBuffer:indices indexBufferOffset:off instanceCount:instances baseVertex:-(NSInteger)min_index baseInstance:0];
    return 1;
}

static void d3d_backend_draw_impl(D3DState *s, uint32_t prim, uint32_t start, uint32_t count, int indexed, int32_t base_vertex, uint32_t min_index, uint32_t num_vertices) {
    s->draws++;
    MTLPrimitiveType pt; uint32_t n;
    int kind = prim_info(prim, count, &pt, &n);
    if (!kind) return;
    int r = setup_draw(s);
    if (!r) return;
    if (!indexed) {
        if (!bind_streams(s, (uint32_t)r & 0xFFFF, start, n, 1)) return;
        if (kind == 2) {
            if (!draw_fan(count, NULL, 0, 1, 0)) return;
        } else [enc drawPrimitives:pt vertexStart:0 vertexCount:n];
    } else {
        uint32_t ib = s->indices;
        if (!ib) return;
        uint32_t inst_count = (s->stream_freq[0] & 0x40000000u) ? (s->stream_freq[0] & 0x3FFFFFFFu) : 1u;
        int64_t first = (int64_t)base_vertex + min_index;
        if (!inst_count || first < 0 || first > UINT32_MAX || !num_vertices) return;
        int i32 = G32(OBJ_F(ib, B_FMT)) == 102;
        uint32_t isz = i32 ? 4 : 2, idata = G32(OBJ_F(ib, B_DATA)), len = G32(OBJ_F(ib, B_LEN));
        if (!skyrim_guest_span(idata, len, 1) || !skyrim_index_span(len, start, n, isz)) return;
        if (!bind_streams(s, (uint32_t)r & 0xFFFF, (uint32_t)first, num_vertices, inst_count)) return;
        uint32_t ioff = start * isz;
        if (kind == 2) {
            if (!draw_fan(count, MEM + idata + ioff, isz, inst_count, min_index)) return;
        } else {
            id<MTLBuffer> ibuf = (ioff & 3) ? nil : static_buf(ib);
            if (!ibuf) ibuf = ring_put(MEM + idata + ioff, n * isz, &ioff);
            if (!ibuf) return;
            [enc drawIndexedPrimitives:pt indexCount:n indexType:i32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16 indexBuffer:ibuf
                     indexBufferOffset:ioff instanceCount:inst_count baseVertex:-(NSInteger)min_index baseInstance:0];
        }
    }
    draws_done++; draws_encoded++;
}

static void d3d_backend_draw_up_impl(D3DState *s, uint32_t prim, uint32_t count, uint32_t vdata, uint32_t vstride, uint32_t idata, uint32_t ifmt, uint32_t min_index, uint32_t num_vertices) {
    s->draws++;
    MTLPrimitiveType pt; uint32_t n;
    int kind = prim_info(prim, count, &pt, &n);
    if (!kind || (idata && (!num_vertices || min_index > UINT32_MAX - num_vertices))) return;
    uint32_t nv = idata ? min_index + num_vertices : n, isz = ifmt == 102 ? 4 : 2;
    if (!skyrim_guest_span(vdata, nv, vstride) || (idata && !skyrim_guest_span(idata, n, isz))) return;
    uint32_t saved_stride = s->stream_stride[0];
    s->stream_stride[0] = vstride;
    int r = setup_draw(s);
    s->stream_stride[0] = saved_stride;
    if (!r) return;
    uint32_t off;
    id<MTLBuffer> vertices = ring_put(MEM + vdata, nv * vstride, &off);
    if (!vertices) return;
    ec_vbuf(vertices, off, 0);
    if (kind == 2) {
        if (!draw_fan(count, idata ? MEM + idata : NULL, isz, 1, 0)) return;
    } else if (idata) {
        uint32_t ioff;
        id<MTLBuffer> indices = ring_put(MEM + idata, n * isz, &ioff);
        if (!indices) return;
        [enc drawIndexedPrimitives:pt indexCount:n indexType:isz == 4 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16 indexBuffer:indices indexBufferOffset:ioff];
    } else [enc drawPrimitives:pt vertexStart:0 vertexCount:n];
    draws_done++; draws_encoded++;
}

static void d3d_backend_clear_impl(D3DState *s, uint32_t count, uint32_t rects, uint32_t flags, uint32_t color, float z, uint32_t stencil) {
    (void)count; (void)rects;   // partial-rect clears are treated as full clears for now
    begin_pass(s, flags, color, z, stencil);
}

// ---- blits ------------------------------------------------------------------------------------------
static id<MTLRenderPipelineState> blit_pso[8];
static id<MTLRenderPipelineState> blit_pipeline(MTLPixelFormat pf) {
    static NSMutableDictionary *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    id<MTLRenderPipelineState> p = cache[@(pf)];
    if (p) return p;
    static id<MTLLibrary> lib;
    if (!lib) {
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct V { float4 p [[position]]; float2 uv; };\n"
            "vertex V bv(uint i [[vertex_id]], constant float4 &r [[buffer(0)]]) { float2 q = float2((i << 1) & 2, i & 2); V v; v.p = float4(q * 2.0 - 1.0, 0, 1); v.p.y = -v.p.y; v.uv = r.xy + q * r.zw; return v; }\n"
            "fragment float4 bf(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s, v.uv); }\n";
        lib = [dev newLibraryWithSource:src options:copts error:nil];
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"bv"]; d.fragmentFunction = [lib newFunctionWithName:@"bf"];
    d.colorAttachments[0].pixelFormat = pf;
    p = [dev newRenderPipelineStateWithDescriptor:d error:nil];
    cache[@(pf)] = p;
    (void)blit_pso;
    return p;
}
static id<MTLSamplerState> blit_samplers[2];
static void blit(id<MTLTexture> src, id<MTLTexture> dst, NSUInteger dlevel, NSUInteger dslice, int linear) {
    if (!src || !dst) return;
    end_pass(); ensure_cmd();
    if (src.sampleCount > 1) {   // MSAA resolve
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = src; rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        rp.colorAttachments[0].resolveTexture = dst; rp.colorAttachments[0].resolveLevel = dlevel; rp.colorAttachments[0].resolveSlice = dslice;
        [[cmd renderCommandEncoderWithDescriptor:rp] endEncoding];
        return;
    }
    if (src.width == (dst.width >> dlevel) && src.height == (dst.height >> dlevel) && src.pixelFormat == dst.pixelFormat) {
        id<MTLBlitCommandEncoder> b = [cmd blitCommandEncoder];
        [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(src.width, src.height, 1)
                 toTexture:dst destinationSlice:dslice destinationLevel:dlevel destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding];
        return;
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst; rp.colorAttachments[0].level = dlevel; rp.colorAttachments[0].slice = dslice;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cmd renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:blit_pipeline(dst.pixelFormat)];
    float r[4] = {0, 0, 1, 1};
    [e setVertexBytes:r length:16 atIndex:0];
    [e setFragmentTexture:src atIndex:0];
    unsigned filter = !!linear;
    if (!blit_samplers[filter]) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        blit_samplers[filter] = [dev newSamplerStateWithDescriptor:sd];
    }
    [e setFragmentSamplerState:blit_samplers[filter] atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}
// FNV_RT_DIAG: the copies between surfaces. StretchRect here ignores both rectangles and copies the
// whole surface to the whole destination, so a call that names a sub-rectangle is a copy this
// backend gets wrong, and it is worth seeing which shapes the game asks for.
static void rt_copy_note(const char *what, uint32_t src, uint32_t srect, uint32_t dst, uint32_t drect, uint32_t filter) {
    static uint32_t seen[32]; static int n;
    if (!diag_rt || !src || !dst || OBJ_KIND(src) != K_SURF || OBJ_KIND(dst) != K_SURF) return;
    uint32_t sw = G32(OBJ_F(src, S_W)), sh = G32(OBJ_F(src, S_H)), sf = G32(OBJ_F(src, S_FMT));
    uint32_t dw = G32(OBJ_F(dst, S_W)), dh = G32(OBJ_F(dst, S_H)), df = G32(OBJ_F(dst, S_FMT));
    uint32_t key = sw * 31u + sh * 131u + sf * 7919u + dw * 65537u + dh * 193u + df * 17u + (srect ? 1u : 0) + (drect ? 2u : 0) + filter * 5u;
    for (int i = 0; i < n; i++) if (seen[i] == key) return;
    if (n >= 32) return;
    seen[n++] = key;
    char sr[48] = "whole", dr[48] = "whole";
    if (srect) snprintf(sr, sizeof sr, "(%u,%u)-(%u,%u)", G32(srect), G32(srect + 4), G32(srect + 8), G32(srect + 12));
    if (drect) snprintf(dr, sizeof dr, "(%u,%u)-(%u,%u)", G32(drect), G32(drect + 4), G32(drect + 8), G32(drect + 12));
    fprintf(stderr, "[rt] frame %llu %s: %ux%u fmt=%u usage=%#x %s -> %ux%u fmt=%u usage=%#x %s filter=%u%s\n", (unsigned long long)present_count, what,
            sw, sh, sf, G32(OBJ_F(src, S_USAGE)), sr, dw, dh, df, G32(OBJ_F(dst, S_USAGE)), dr, filter,
            (srect || drect) ? "  <- a rectangle that is ignored" : "");
}
static void d3d_backend_stretch_impl(D3DState *s, uint32_t src, uint32_t srect, uint32_t dst, uint32_t drect, uint32_t filter) {
    (void)s;
    rt_copy_note("StretchRect", src, srect, dst, drect, filter);
    NSUInteger sl, ss, dl, dsl;
    id<MTLTexture> a = surf_target(src, &sl, &ss), b = surf_target(dst, &dl, &dsl);
    if (!a || !b || a == b) return;
    if (a.pixelFormat >= MTLPixelFormatDepth16Unorm && a.pixelFormat <= MTLPixelFormatX32_Stencil8) {
        if (a.pixelFormat == b.pixelFormat && a.width == MAX(1u, b.width >> dl) &&
            a.height == MAX(1u, b.height >> dl) && a.sampleCount == 1 && b.sampleCount == 1)
            blit(a, b, dl, dsl, 0);
        return;
    }
    blit(a, b, dl, dsl, filter >= 2);
}
static void d3d_backend_colorfill_impl(D3DState *s, uint32_t surf, uint32_t rect, uint32_t color) {
    (void)rect;
    uint32_t saved[4]; memcpy(saved, s->rt, sizeof saved); uint32_t sd = s->ds;
    memset(s->rt, 0, sizeof s->rt); s->rt[0] = surf; s->ds = 0;
    rt_colorfill = 1;
    begin_pass(s, 1, color, 1, 0);
    rt_colorfill = 0;
    end_pass();
    memcpy(s->rt, saved, sizeof saved); s->ds = sd;
}
static void d3d_backend_readback_impl(D3DState *s, uint32_t rt, uint32_t dst) {
    (void)s;
    rt_copy_note("GetRenderTargetData", rt, 0, dst, 0, 0);
    if (!rt || !dst || OBJ_KIND(rt) != K_SURF || OBJ_KIND(dst) != K_SURF) return;
    NSUInteger sl = 0, ss = 0;
    id<MTLTexture> src = surf_target(rt, &sl, &ss);
    if (!src) return;
    uint32_t dw = G32(OBJ_F(dst, S_W)), dh = G32(OBJ_F(dst, S_H)), dfmt = G32(OBJ_F(dst, S_FMT));
    if (!dw || !dh || d3d_fmt_block(dfmt)) return;
    Fmt f = fmt_map(dfmt);
    MTLPixelFormat pf = f.pf != MTLPixelFormatInvalid ? f.pf : src.pixelFormat;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:dw height:dh mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> staging = [dev newTextureWithDescriptor:td];
    if (!staging) return;
    end_pass(); ensure_cmd();
    NSUInteger sw = MAX((NSUInteger)1, src.width >> sl), sh = MAX((NSUInteger)1, src.height >> sl);
    if (src.sampleCount == 1 && sw == dw && sh == dh && src.pixelFormat == pf) {
        id<MTLBlitCommandEncoder> b = [cmd blitCommandEncoder];
        [b copyFromTexture:src sourceSlice:ss sourceLevel:sl sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(dw, dh, 1)
                 toTexture:staging destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding];
    } else {
        blit(src, staging, 0, 0, 1);
    }
    end_pass();
    [cmd commit];
    [cmd waitUntilCompleted];
    cmd = nil;
    uint32_t pitch = 0, sz = 0;
    uint8_t *out = d3d_surf_write_begin(dst, &pitch, &sz);
    if (out) {
        if (dfmt == 20) { // D3DFMT_R8G8B8 (24-bit BGR)
            size_t bpr = (size_t)dw * 4;
            uint8_t *tmp = malloc(bpr * dh);
            if (tmp) {
                [staging getBytes:tmp bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, dw, dh) mipmapLevel:0];
                for (uint32_t y = 0; y < dh && (uint64_t)(y + 1) * pitch <= sz; y++) {
                    const uint8_t *sp = tmp + (size_t)y * bpr;
                    uint8_t *dp = out + (size_t)y * pitch;
                    for (uint32_t x = 0; x < dw; x++) {
                        dp[0] = sp[0]; dp[1] = sp[1]; dp[2] = sp[2];
                        sp += 4; dp += 3;
                    }
                }
                free(tmp);
            }
        } else if ((uint64_t)pitch * dh <= sz) {
            [staging getBytes:out bytesPerRow:pitch fromRegion:MTLRegionMake2D(0, 0, dw, dh) mipmapLevel:0];
        }
    }
    d3d_surf_write_end(dst);
}

// ---- resource lifetime --------------------------------------------------------------------------------
// Shader prewarm: the game creates (nearly) all its shaders at boot. Compile each one's default
// variant now, on background threads, before any frame needs it.
//
// It used to throw the result away and rely on it having warmed Metal's on-disk source cache, so
// the draw that needed that variant compiled it a second time and merely hit the cache -- which is
// still a compile on the frame's thread, and on a cold cache it is the whole cost. The compiled
// function is now published into the shader's variant cache instead, so the draw finds it already
// made. What prewarm cannot cover are the variants it does not know at boot: a pixel shader's
// depth_mask depends on which textures a draw binds. Those are what the asynchronous path is for.
// FNV_NO_PREWARM=1 disables.
// FNV_PREWARM_DISCARD=1 puts the old throw-it-away behaviour back, so the two can be compared.
static void prewarm_shader(uint32_t o) {
    static int off = -1, discard;
    if (off < 0) {
        off = getenv("FNV_NO_PREWARM") != NULL;
        discard = getenv("FNV_PREWARM_DISCARD") != NULL;
    }
    if (off) return;
    // Boot shaders are created before the first Present. Shaders created lazily mid-gameplay
    // are needed right away on the frame's thread, so queuing a depth_mask=0 prewarm here
    // races with shader_compile() in MTLCompilerService and doubles compile stalls.
    if (present_count > 0) return;
    if (discard) {
        SMInfo ri; char rerr[256];
        const uint32_t *rt = (const uint32_t *)(void *)(MEM + G32(OBJ_F(o, 0)));
        uint32_t rn = G32(OBJ_F(o, 1));
        if (!sm_reflect(rt, rn, &ri, rerr, sizeof rerr)) return;
        ri.depth_mask_in = 0;
        char *rmsl = sm_translate(rt, rn, &ri, NULL, 0, rerr, sizeof rerr);
        if (!rmsl) return;
        NSString *rsrc = shader_cold_tag()[0] ? [NSString stringWithFormat:@"%s%s", rmsl, shader_cold_tag()]
                                              : [NSString stringWithUTF8String:rmsl];
        free(rmsl);
        warm_post(^{ (void)[dev newLibraryWithSource:rsrc options:copts error:nil]; });
        return;
    }
    HShader *h = host_shader(o);                       // also reflects, and owns the variant cache
    if (!h) return;
    SMInfo info = h->info;
    info.depth_mask_in = 0;
    uint32_t code = G32(OBJ_F(o, 0)), ntok = G32(OBJ_F(o, 1));
    uint32_t *tok = tok_copy(code, ntok);              // the game may free its copy; this one is ours
    if (!tok) return;
    uint32_t key = shader_var_key(NULL, 0, 0);
    static uint32_t warmed;
    uint32_t mine = ++warmed;
    warm_post(^{
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        (void)shader_compile(h, tok, ntok, info, NULL, 0, key, code, 0);
        uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;
        if (dt > 40000000) fprintf(stderr, "[metal] prewarm %u: %.0f ms (%s)\n", mine, (double)dt / 1e6,
                                   info.is_ps ? "ps" : "vs");
        free(tok);
    });
}
static void d3d_backend_created_impl(uint32_t o) {
    if (o && (OBJ_KIND(o) == K_VS || OBJ_KIND(o) == K_PS)) prewarm_shader(o);
}
static void d3d_backend_dirty_impl(uint32_t o) {
    if (!o) return;
    if (OBJ_KIND(o) == K_VB || OBJ_KIND(o) == K_IB) { P32(OBJ_F(o, B_DIRTY), 1); return; }
    if (OBJ_KIND(o) != K_SURF) return;
    P32(OBJ_F(o, S_DIRTY), 1);
    uint32_t cont = G32(OBJ_F(o, S_CONT));
    if (cont) P32(OBJ_F(cont, T_DIRTY), 1);
}
static void d3d_backend_release_impl(uint32_t o) {
    uint32_t k = OBJ_KIND(o);
    if (k != K_TEX && k != K_CUBE && k != K_SURF && k != K_VS && k != K_PS && k != K_VB && k != K_IB) return;
    uint32_t i = G32(host_field(o));
    if (!i) return;
    if (k == K_TEX || k == K_CUBE || k == K_SURF) { memset(ec.ftex, 0, sizeof ec.ftex); memset(ec.vtex, 0, sizeof ec.vtex); }
    if (k == K_VB || k == K_IB) memset(ec.vbuf, 0, sizeof ec.vbuf);
    host_drop(o);
}

// ---- window / present ---------------------------------------------------------------------------------
// FNV_DUMP_FRAMES="300,1200,..." : save those frames' backbuffer as frame_<n>.png (GPU readback)
static int want_dump(uint64_t f) {
    static char list[512]; static int init;
    if (!init) { init = 1; const char *e = getenv("FNV_DUMP_FRAMES"); if (e) snprintf(list, sizeof list, ",%s,", e); }
    if (!list[0]) return 0;
    char k[32]; snprintf(k, sizeof k, ",%llu,", (unsigned long long)f);
    return strstr(list, k) != NULL;
}
static void dump_png(id<MTLTexture> src, uint64_t frame) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:src.width height:src.height mipmapped:NO];
    d.storageMode = MTLStorageModeShared; d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    blit(src, t, 0, 0, 0);
    end_pass();
    [cmd commit]; [cmd waitUntilCompleted]; cmd = nil; ensure_cmd();
    size_t w = t.width, h = t.height, bpr = w * 4;
    uint8_t *px = malloc(bpr * h);
    [t getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, bpr, cs, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    char path[512];
    const char *dir = getenv("FNV_DUMP_DIR");
    if (dir && dir[0]) snprintf(path, sizeof path, "%s/frame_%llu.png", dir, (unsigned long long)frame);
    else snprintf(path, sizeof path, "frame_%llu.png", (unsigned long long)frame);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    CGImageDestinationAddImage(dst, img, NULL); CGImageDestinationFinalize(dst);
    CFRelease(dst); CFRelease(url); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs); free(px);
    fprintf(stderr, "[metal] dumped %s (%zux%zu)\n", path, w, h);
}

// ---- recorder ---------------------------------------------------------------------------------------------
// FNV_RECORD=<file.mov> : every presented frame is scaled on the GPU into a pooled CVPixelBuffer and
// appended to a hardware H.264 stream with its wall-clock timestamp. Fragmented, so a killed run still
// leaves a playable file. FNV_RECORD_SIZE=WxH (default 1920x1080).
static AVAssetWriter *rec_writer;
static AVAssetWriterInput *rec_input;
static AVAssetWriterInputPixelBufferAdaptor *rec_adaptor;
static CVMetalTextureCacheRef rec_cache;
static dispatch_queue_t rec_q;
static uint64_t rec_t0, rec_frames, rec_dropped;
static int rec_w, rec_h, rec_on;
static void rec_finish(void) {
    if (!rec_on) return;
    rec_on = 0;
    dispatch_sync(rec_q, ^{});
    [rec_input markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [rec_writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    fprintf(stderr, "[rec] finished %s: %llu frames, %llu dropped, status %ld\n", rec_writer.outputURL.path.UTF8String,
            (unsigned long long)rec_frames, (unsigned long long)rec_dropped, (long)rec_writer.status);
}
static void rec_init(void) {
    const char *path = getenv("FNV_RECORD");
    if (!path) return;
    rec_w = 1920; rec_h = 1080;
    const char *sz = getenv("FNV_RECORD_SIZE");
    if (sz) sscanf(sz, "%dx%d", &rec_w, &rec_h);
    NSURL *url = [NSURL fileURLWithPath:@(path)];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    NSError *err = nil;
    rec_writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeQuickTimeMovie error:&err];
    if (!rec_writer) { fprintf(stderr, "[rec] %s\n", err.localizedDescription.UTF8String); return; }
    rec_writer.movieFragmentInterval = CMTimeMake(5, 1);
    NSDictionary *vs = @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(rec_w), AVVideoHeightKey: @(rec_h),
                         AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @(16000000), AVVideoExpectedSourceFrameRateKey: @60,
                                                            AVVideoMaxKeyFrameIntervalKey: @120}};
    rec_input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vs];
    rec_input.expectsMediaDataInRealTime = YES;
    rec_adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:rec_input
        sourcePixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(rec_w),
                                      (id)kCVPixelBufferHeightKey: @(rec_h), (id)kCVPixelBufferMetalCompatibilityKey: @YES,
                                      (id)kCVPixelBufferIOSurfacePropertiesKey: @{}}];
    [rec_writer addInput:rec_input];
    if (![rec_writer startWriting]) { fprintf(stderr, "[rec] startWriting: %s\n", rec_writer.error.localizedDescription.UTF8String); return; }
    [rec_writer startSessionAtSourceTime:kCMTimeZero];
    CVMetalTextureCacheCreate(NULL, NULL, dev, NULL, &rec_cache);
    rec_q = dispatch_queue_create("fnv.rec", DISPATCH_QUEUE_SERIAL);
    rec_on = 1;
    atexit(rec_finish);
    fprintf(stderr, "[rec] recording %dx%d to %s\n", rec_w, rec_h, path);
}
// called inside present, before the command buffer is committed
static void rec_frame(id<MTLTexture> src) {
    if (!rec_on || !src || src.sampleCount > 1) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!rec_t0) rec_t0 = now;
    if (!rec_input.readyForMoreMediaData || !rec_adaptor.pixelBufferPool) { rec_dropped++; return; }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, rec_adaptor.pixelBufferPool, &pb) != kCVReturnSuccess) { rec_dropped++; return; }
    CVMetalTextureRef mt = NULL;
    CVMetalTextureCacheCreateTextureFromImage(NULL, rec_cache, pb, NULL, MTLPixelFormatBGRA8Unorm, (size_t)rec_w, (size_t)rec_h, 0, &mt);
    id<MTLTexture> dst = mt ? CVMetalTextureGetTexture(mt) : nil;
    if (!dst) { if (mt) CFRelease(mt); CVPixelBufferRelease(pb); rec_dropped++; return; }
    blit(src, dst, 0, 0, 1);
    CMTime t = CMTimeMake((int64_t)((now - rec_t0) / 1000), 1000000);
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> b) {
        (void)b;
        dispatch_async(rec_q, ^{
            if (rec_on && rec_input.readyForMoreMediaData && [rec_adaptor appendPixelBuffer:pb withPresentationTime:t]) rec_frames++;
            else rec_dropped++;
            CFRelease(mt); CVPixelBufferRelease(pb);
        });
    }];
}

// ---- post-process (SMAA 1x) & MetalFX Spatial upscaling -----------------------------------------------
static id<MTLTexture> resolve_1x_tex;
static id<MTLTexture> resolve_to_1x(id<MTLTexture> src) {
    if (!src || src.sampleCount <= 1) return src;
    if (!resolve_1x_tex || resolve_1x_tex.width != src.width || resolve_1x_tex.height != src.height ||
        resolve_1x_tex.pixelFormat != src.pixelFormat) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:src.width height:src.height mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        resolve_1x_tex = [dev newTextureWithDescriptor:d];
    }
    blit(src, resolve_1x_tex, 0, 0, 0);
    return resolve_1x_tex;
}

static id<MTLRenderPipelineState> smaa_edge_pso, smaa_weight_pso, smaa_blend_pso;
static id<MTLSamplerState> smaa_nearest_samp, smaa_linear_samp;
static id<MTLTexture> smaa_edges, smaa_weights, smaa_out;
static int smaa_init_failed;

static int smaa_ensure_pipelines(void) {
    if (smaa_init_failed) return 0;
    if (smaa_edge_pso) return smaa_nearest_samp && smaa_linear_samp;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct SV { float4 p [[position]]; float2 uv; };\n"
        "vertex SV smaa_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  SV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "static inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }\n"
        "static inline float edge_delta(float3 a, float3 b) {\n"
        "  float3 d = abs(a - b);\n"
        "  return max(abs(luma(a) - luma(b)), 0.5 * max(d.r, max(d.g, d.b)));\n"
        "}\n"
        "fragment float2 smaa_edge_fs(SV v [[stage_in]], texture2d<float> col [[texture(0)]], sampler sN [[sampler(0)]]) {\n"
        "  float2 px = 1.0 / float2(col.get_width(), col.get_height());\n"
        "  float3 c = col.sample(sN, v.uv).rgb;\n"
        "  float3 cL = col.sample(sN, v.uv + float2(-px.x, 0.0)).rgb;\n"
        "  float3 cT = col.sample(sN, v.uv + float2(0.0, -px.y)).rgb;\n"
        "  float dL = edge_delta(c, cL);\n"
        "  float dT = edge_delta(c, cT);\n"
        "  if (dL < 0.08 && dT < 0.08) return float2(0.0);\n"
        "  float3 cR = col.sample(sN, v.uv + float2(px.x, 0.0)).rgb;\n"
        "  float3 cB = col.sample(sN, v.uv + float2(0.0, px.y)).rgb;\n"
        "  float3 cLL = col.sample(sN, v.uv + float2(-2.0 * px.x, 0.0)).rgb;\n"
        "  float3 cTT = col.sample(sN, v.uv + float2(0.0, -2.0 * px.y)).rgb;\n"
        "  float dR = edge_delta(c, cR), dB = edge_delta(c, cB);\n"
        "  float dLL = edge_delta(cL, cLL), dTT = edge_delta(cT, cTT);\n"
        "  float maxCross = max(max(dL, dR), max(dT, dB));\n"
        "  float eH = (dT >= 0.08 && dT >= 0.5 * max(maxCross, dTT)) ? 1.0 : 0.0;\n"
        "  float eV = (dL >= 0.08 && dL >= 0.5 * max(maxCross, dLL)) ? 1.0 : 0.0;\n"
        "  return float2(eH, eV);\n"
        "}\n"
        "fragment float4 smaa_weight_fs(SV v [[stage_in]], texture2d<float> edges [[texture(0)]], sampler sN [[sampler(0)]]) {\n"
        "  float2 px = 1.0 / float2(edges.get_width(), edges.get_height());\n"
        "  float2 e = edges.sample(sN, v.uv).rg;\n"
        "  float4 w = float4(0.0);\n"
        "  if (e.r > 0.5) {\n"
        "    float d1 = 0.0, d2 = 0.0;\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(-float(k) * px.x, 0.0)).r <= 0.5) break;\n"
        "      d1 += 1.0;\n"
        "    }\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(float(k) * px.x, 0.0)).r <= 0.5) break;\n"
        "      d2 += 1.0;\n"
        "    }\n"
        "    float cTL = edges.sample(sN, v.uv + float2(-d1 * px.x, -px.y)).g;\n"
        "    float cBL = edges.sample(sN, v.uv + float2(-d1 * px.x, 0.0)).g;\n"
        "    float cTR = edges.sample(sN, v.uv + float2((d2 + 1.0) * px.x, -px.y)).g;\n"
        "    float cBR = edges.sample(sN, v.uv + float2((d2 + 1.0) * px.x, 0.0)).g;\n"
        "    float y1 = (cBL > 0.5 && cTL < 0.5) ? 0.5 : ((cTL > 0.5 && cBL < 0.5) ? -0.5 : 0.0);\n"
        "    float y2 = (cBR > 0.5 && cTR < 0.5) ? 0.5 : ((cTR > 0.5 && cBR < 0.5) ? -0.5 : 0.0);\n"
        "    float len = d1 + d2 + 1.0;\n"
        "    float y = mix(y1, y2, (d1 + 0.5) / len);\n"
        "    if (y1 * y2 > 0.0) y *= 0.25;\n"
        "    w.r = max(y, 0.0); w.g = max(-y, 0.0);\n"
        "  }\n"
        "  if (e.g > 0.5) {\n"
        "    float d1 = 0.0, d2 = 0.0;\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(0.0, -float(k) * px.y)).g <= 0.5) break;\n"
        "      d1 += 1.0;\n"
        "    }\n"
        "    for (int k = 1; k < 16; k++) {\n"
        "      if (edges.sample(sN, v.uv + float2(0.0, float(k) * px.y)).g <= 0.5) break;\n"
        "      d2 += 1.0;\n"
        "    }\n"
        "    float cLT = edges.sample(sN, v.uv + float2(-px.x, -d1 * px.y)).r;\n"
        "    float cRT = edges.sample(sN, v.uv + float2(0.0, -d1 * px.y)).r;\n"
        "    float cLB = edges.sample(sN, v.uv + float2(-px.x, (d2 + 1.0) * px.y)).r;\n"
        "    float cRB = edges.sample(sN, v.uv + float2(0.0, (d2 + 1.0) * px.y)).r;\n"
        "    float x1 = (cRT > 0.5 && cLT < 0.5) ? 0.5 : ((cLT > 0.5 && cRT < 0.5) ? -0.5 : 0.0);\n"
        "    float x2 = (cRB > 0.5 && cLB < 0.5) ? 0.5 : ((cLB > 0.5 && cRB < 0.5) ? -0.5 : 0.0);\n"
        "    float len = d1 + d2 + 1.0;\n"
        "    float x = mix(x1, x2, (d1 + 0.5) / len);\n"
        "    if (x1 * x2 > 0.0) x *= 0.25;\n"
        "    w.b = max(x, 0.0); w.a = max(-x, 0.0);\n"
        "  }\n"
        "  return w;\n"
        "}\n"
        "fragment float4 smaa_blend_fs(SV v [[stage_in]], texture2d<float> col [[texture(0)]],\n"
        "                              texture2d<float> weights [[texture(1)]],\n"
        "                              sampler sN [[sampler(0)]], sampler sL [[sampler(1)]]) {\n"
        "  float2 px = 1.0 / float2(col.get_width(), col.get_height());\n"
        "  float2 w0 = weights.sample(sN, v.uv).rb;\n"
        "  float wTop = w0.x, wLeft = w0.y;\n"
        "  float wBot = weights.sample(sN, v.uv + float2(0.0, px.y)).g;\n"
        "  float wRight = weights.sample(sN, v.uv + float2(px.x, 0.0)).a;\n"
        "  float hMax = max(wTop, wBot), vMax = max(wLeft, wRight);\n"
        "  if (hMax < 1e-5 && vMax < 1e-5) return col.sample(sN, v.uv);\n"
        "  if (hMax > vMax) {\n"
        "    float s = wTop + wBot;\n"
        "    float4 c1 = col.sample(sL, v.uv + float2(0.0, -wTop * px.y));\n"
        "    float4 c2 = col.sample(sL, v.uv + float2(0.0, wBot * px.y));\n"
        "    return (c1 * wTop + c2 * wBot) / s;\n"
        "  } else {\n"
        "    float s = wLeft + wRight;\n"
        "    float4 c1 = col.sample(sL, v.uv + float2(-wLeft * px.x, 0.0));\n"
        "    float4 c2 = col.sample(sL, v.uv + float2(wRight * px.x, 0.0));\n"
        "    return (c1 * wLeft + c2 * wRight) / s;\n"
        "  }\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:copts error:&err];
    if (!lib) {
        fprintf(stderr, "[smaa] shader compile error: %s\n", err.localizedDescription.UTF8String);
        smaa_init_failed = 1;
        return 0;
    }
    id<MTLFunction> vs = [lib newFunctionWithName:@"smaa_vs"];
    id<MTLFunction> fEdge = [lib newFunctionWithName:@"smaa_edge_fs"];
    id<MTLFunction> fWeight = [lib newFunctionWithName:@"smaa_weight_fs"];
    id<MTLFunction> fBlend = [lib newFunctionWithName:@"smaa_blend_fs"];

    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vs;
    d.fragmentFunction = fEdge;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRG8Unorm;
    smaa_edge_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!smaa_edge_pso) {
        fprintf(stderr, "[smaa] edge PSO error: %s\n", err.localizedDescription.UTF8String);
        smaa_init_failed = 1;
        return 0;
    }
    d.fragmentFunction = fWeight;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    smaa_weight_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!smaa_weight_pso) {
        fprintf(stderr, "[smaa] weight PSO error: %s\n", err.localizedDescription.UTF8String);
        smaa_edge_pso = nil; smaa_init_failed = 1;
        return 0;
    }
    d.fragmentFunction = fBlend;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    smaa_blend_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!smaa_blend_pso) {
        fprintf(stderr, "[smaa] blend PSO error: %s\n", err.localizedDescription.UTF8String);
        smaa_edge_pso = nil; smaa_weight_pso = nil; smaa_init_failed = 1;
        return 0;
    }

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
    smaa_nearest_samp = [dev newSamplerStateWithDescriptor:sd];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    smaa_linear_samp = [dev newSamplerStateWithDescriptor:sd];
    return smaa_nearest_samp && smaa_linear_samp;
}

static id<MTLTexture> smaa_make_rt(MTLPixelFormat pf, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:td];
}

static id<MTLTexture> run_smaa(id<MTLTexture> src) {
    if (!src || src.pixelFormat != MTLPixelFormatBGRA8Unorm || !smaa_ensure_pipelines()) return src;
    NSUInteger w = src.width, h = src.height;
    if (!smaa_edges || !smaa_weights || !smaa_out || smaa_edges.width != w || smaa_edges.height != h) {
        smaa_edges = smaa_make_rt(MTLPixelFormatRG8Unorm, w, h);
        smaa_weights = smaa_make_rt(MTLPixelFormatRGBA8Unorm, w, h);
        smaa_out = smaa_make_rt(MTLPixelFormatBGRA8Unorm, w, h);
        if (!smaa_edges || !smaa_weights || !smaa_out) {
            smaa_edges = smaa_weights = smaa_out = nil;
            return src;
        }
    }
    end_pass(); ensure_cmd();
    if (!cmd) return src;

    // Pass 1: Edge detection
    MTLRenderPassDescriptor *rp1 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp1.colorAttachments[0].texture = smaa_edges;
    rp1.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp1.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e1 = [cmd renderCommandEncoderWithDescriptor:rp1];
    if (!e1) return src;
    [e1 setRenderPipelineState:smaa_edge_pso];
    [e1 setFragmentTexture:src atIndex:0];
    [e1 setFragmentSamplerState:smaa_nearest_samp atIndex:0];
    [e1 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e1 endEncoding];

    // Pass 2: Blending weights
    MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp2.colorAttachments[0].texture = smaa_weights;
    rp2.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e2 = [cmd renderCommandEncoderWithDescriptor:rp2];
    if (!e2) return src;
    [e2 setRenderPipelineState:smaa_weight_pso];
    [e2 setFragmentTexture:smaa_edges atIndex:0];
    [e2 setFragmentSamplerState:smaa_nearest_samp atIndex:0];
    [e2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e2 endEncoding];

    // Pass 3: Neighborhood blending
    MTLRenderPassDescriptor *rp3 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp3.colorAttachments[0].texture = smaa_out;
    rp3.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp3.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e3 = [cmd renderCommandEncoderWithDescriptor:rp3];
    if (!e3) return src;
    [e3 setRenderPipelineState:smaa_blend_pso];
    [e3 setFragmentTexture:src atIndex:0];
    [e3 setFragmentTexture:smaa_weights atIndex:1];
    [e3 setFragmentSamplerState:smaa_nearest_samp atIndex:0];
    [e3 setFragmentSamplerState:smaa_linear_samp atIndex:1];
    [e3 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e3 endEncoding];

    return smaa_out;
}

static id<MTLRenderPipelineState> fxaa_pso;
static id<MTLSamplerState> fxaa_samp;
static id<MTLTexture> fxaa_out;
static int fxaa_init_failed;

static int fxaa_ensure_pipelines(void) {
    if (fxaa_init_failed) return 0;
    if (fxaa_pso) return fxaa_samp != nil;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct SV { float4 p [[position]]; float2 uv; };\n"
        "vertex SV fxaa_vs(uint i [[vertex_id]]) {\n"
        "  float2 q = float2((i << 1) & 2, i & 2);\n"
        "  SV v; v.p = float4(q * 2.0 - 1.0, 0.0, 1.0); v.p.y = -v.p.y; v.uv = q; return v;\n"
        "}\n"
        "static inline float fxaa_luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }\n"
        "fragment float4 fxaa_fs(SV v [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {\n"
        "  float2 rcp = 1.0 / float2(tex.get_width(), tex.get_height());\n"
        "  float3 rgbM  = tex.sample(s, v.uv).rgb;\n"
        "  float3 rgbNW = tex.sample(s, v.uv + float2(-1.0, -1.0) * rcp).rgb;\n"
        "  float3 rgbNE = tex.sample(s, v.uv + float2( 1.0, -1.0) * rcp).rgb;\n"
        "  float3 rgbSW = tex.sample(s, v.uv + float2(-1.0,  1.0) * rcp).rgb;\n"
        "  float3 rgbSE = tex.sample(s, v.uv + float2( 1.0,  1.0) * rcp).rgb;\n"
        "  float lM = fxaa_luma(rgbM), lNW = fxaa_luma(rgbNW), lNE = fxaa_luma(rgbNE);\n"
        "  float lSW = fxaa_luma(rgbSW), lSE = fxaa_luma(rgbSE);\n"
        "  float lMin = min(lM, min(min(lNW, lNE), min(lSW, lSE)));\n"
        "  float lMax = max(lM, max(max(lNW, lNE), max(lSW, lSE)));\n"
        "  if (lMax - lMin < max(0.0312, lMax * 0.125)) return float4(rgbM, 1.0);\n"
        "  float2 dir = float2(-((lNW + lNE) - (lSW + lSE)), ((lNW + lSW) - (lNE + lSE)));\n"
        "  float dirReduce = max((lNW + lNE + lSW + lSE) * (0.25 * (1.0 / 8.0)), 1.0 / 128.0);\n"
        "  float rcpDirMin = 1.0 / (min(abs(dir.x), abs(dir.y)) + dirReduce);\n"
        "  dir = clamp(dir * rcpDirMin, float2(-8.0), float2(8.0)) * rcp;\n"
        "  float3 rgbA = 0.5 * (tex.sample(s, v.uv + dir * (1.0 / 3.0 - 0.5)).rgb +\n"
        "                      tex.sample(s, v.uv + dir * (2.0 / 3.0 - 0.5)).rgb);\n"
        "  float3 rgbB = rgbA * 0.5 + 0.25 * (tex.sample(s, v.uv + dir * -0.5).rgb +\n"
        "                                     tex.sample(s, v.uv + dir *  0.5).rgb);\n"
        "  float lB = fxaa_luma(rgbB);\n"
        "  return float4((lB < lMin || lB > lMax) ? rgbA : rgbB, 1.0);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:copts error:&err];
    if (!lib) {
        fprintf(stderr, "[fxaa] shader compile error: %s\n", err.localizedDescription.UTF8String);
        fxaa_init_failed = 1;
        return 0;
    }
    id<MTLFunction> vs = [lib newFunctionWithName:@"fxaa_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"fxaa_fs"];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vs;
    d.fragmentFunction = fs;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    fxaa_pso = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!fxaa_pso) {
        fprintf(stderr, "[fxaa] pipeline error: %s\n", err.localizedDescription.UTF8String);
        fxaa_init_failed = 1;
        return 0;
    }
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    fxaa_samp = [dev newSamplerStateWithDescriptor:sd];
    if (!fxaa_samp) { fxaa_pso = nil; fxaa_init_failed = 1; return 0; }
    return 1;
}

static id<MTLTexture> run_fxaa(id<MTLTexture> src) {
    if (!src || src.pixelFormat != MTLPixelFormatBGRA8Unorm || !fxaa_ensure_pipelines()) return src;
    NSUInteger w = src.width, h = src.height;
    if (!fxaa_out || fxaa_out.width != w || fxaa_out.height != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        fxaa_out = [dev newTextureWithDescriptor:td];
    }
    if (!fxaa_out) return src;
    end_pass(); ensure_cmd();
    if (!cmd) return src;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = fxaa_out;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cmd renderCommandEncoderWithDescriptor:rp];
    if (!e) return src;
    [e setRenderPipelineState:fxaa_pso];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentSamplerState:fxaa_samp atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return fxaa_out;
}

static const char *aa_name(void) {
    int aa = fnv_graphics_aa();
    return aa == 1 ? "smaa" : (aa == 2 ? "fxaa" : "off");
}

static id<MTLFXSpatialScaler> mfx_scaler;
static id<MTLTexture> mfx_out;
// Headless bilinear parity: a windowed present scales the final texture into the
// drawable; with no drawable (benchmarks/dumps) we scale it explicitly so both
// upscalers pay for an output-resolution pass and dumps are output-sized.
static id<MTLTexture> linear_out;
static NSUInteger linear_out_w, linear_out_h;
static NSUInteger mfx_in_w, mfx_in_h, mfx_out_w, mfx_out_h;
static MTLPixelFormat mfx_in_fmt;

// Drop the previous mode's full-size textures. Standard command buffers retain
// their in-flight resources, so changing a live setting needs no GPU wait.
static void select_postprocess(int aa, int upscaler) {
    static int previous_aa = -1, previous_upscaler = -1;
    if (aa == previous_aa && upscaler == previous_upscaler) return;
    if (aa != 1) smaa_edges = smaa_weights = smaa_out = nil;
    if (aa != 2) fxaa_out = nil;
    if (upscaler != 1) {
        mfx_scaler = nil;
        mfx_out = nil;
    }
    previous_aa = aa;
    previous_upscaler = upscaler;
}

static id<MTLTexture> run_metalfx_spatial(id<MTLTexture> src, NSUInteger outW, NSUInteger outH, id<MTLTexture> directTarget) {
    if (!src || !outW || !outH) return nil;
    if (![MTLFXSpatialScalerDescriptor supportsDevice:dev]) return nil;
    if (!mfx_scaler || mfx_in_w != src.width || mfx_in_h != src.height ||
        mfx_out_w != outW || mfx_out_h != outH || mfx_in_fmt != src.pixelFormat) {
        MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
        desc.colorTextureFormat = src.pixelFormat;
        desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        desc.inputWidth = src.width;
        desc.inputHeight = src.height;
        desc.outputWidth = outW;
        desc.outputHeight = outH;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        mfx_scaler = [desc newSpatialScalerWithDevice:dev];
        if (!mfx_scaler) {
            fprintf(stderr, "[metalfx] failed to create spatial scaler (%lux%lu -> %lux%lu)\n",
                    (unsigned long)src.width, (unsigned long)src.height, (unsigned long)outW, (unsigned long)outH);
            return nil;
        }
        mfx_out = nil;
        mfx_in_w = src.width; mfx_in_h = src.height;
        mfx_out_w = outW; mfx_out_h = outH;
        mfx_in_fmt = src.pixelFormat;
        fprintf(stderr, "[metalfx] spatial scaler %lux%lu -> %lux%lu (AA=%s)\n",
                (unsigned long)mfx_in_w, (unsigned long)mfx_in_h, (unsigned long)mfx_out_w, (unsigned long)mfx_out_h,
                aa_name());
    }
    MTLTextureUsage req = mfx_scaler.colorTextureUsage;
    if ((src.usage & req) != req) return nil;
    MTLTextureUsage outReq = mfx_scaler.outputTextureUsage;
    id<MTLTexture> dst = nil;
    if (directTarget && directTarget.width == outW && directTarget.height == outH &&
        directTarget.pixelFormat == MTLPixelFormatBGRA8Unorm &&
        (directTarget.usage & outReq) == outReq) {
        dst = directTarget;
    } else {
        if (!mfx_out || mfx_out.width != outW || mfx_out.height != outH) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:outW height:outH mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = outReq | MTLTextureUsageShaderRead;
            mfx_out = [dev newTextureWithDescriptor:td];
            if (!mfx_out) { mfx_scaler = nil; return nil; }
        }
        dst = mfx_out;
    }
    end_pass(); ensure_cmd();
    if (!cmd) return nil;
    mfx_scaler.colorTexture = src;
    mfx_scaler.inputContentWidth = src.width;
    mfx_scaler.inputContentHeight = src.height;
    mfx_scaler.outputTexture = dst;
    [mfx_scaler encodeToCommandBuffer:cmd];
    return dst;
}

static int allocate_upload_rings(void) {
    uint32_t size = RING_SIZE;
#if TARGET_OS_IOS && !TARGET_OS_MACCATALYST && !defined(FNV_PROBE)
    size = skyrim_ios_ring_capacity(NSProcessInfo.processInfo.physicalMemory);
#endif
    for (; size; size = skyrim_smaller_ring(size)) {
        for (int i = 0; i < 3; i++) {
            ring[i] = [dev newBufferWithLength:size
                options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
            if (!ring[i]) break;
        }
        if (ring[0] && ring[1] && ring[2]) {
            ring_capacity = size;
            fprintf(stderr, "[metal] upload rings: %u MiB x 3\n", size >> 20);
            return 1;
        }
        for (int i = 0; i < 3; i++) ring[i] = nil;
        fprintf(stderr, "[metal] unable to allocate %u MiB x 3\n", size >> 20);
    }
    return 0;
}

int d3d_backend_init(D3DState *s) {
    if (inflight) return 1; // one shared device, do not replace in-flight resources
    trace_metal = getenv("FNV_TRACE_METAL") != NULL;
    unsigned outW = fnv_output_width() ? fnv_output_width() : s->width;
    unsigned outH = fnv_output_height() ? fnv_output_height() : s->height;
    dev = MTLCreateSystemDefaultDevice();
    queue = [dev newCommandQueue];
    BOOL headless = getenv("FNV_HEADLESS") != NULL;
    if (dev && !headless) layer = fnv_surface(dev, CGSizeMake(outW, outH));
    pipe_tab = calloc(PIPE_TAB, sizeof *pipe_tab);
    if (!dev || !queue || (!headless && !layer) || !pipe_tab || !allocate_upload_rings()) {
        fprintf(stderr, "[metal] initialization failed: device=%d queue=%d surface=%d pipelines=%d\n",
                dev != nil, queue != nil, layer != nil, pipe_tab != NULL);
        free(pipe_tab); pipe_tab = NULL;
        queue = nil; layer = nil; dev = nil;
        return 0;
    }
    bc_ok = dev.supportsBCTextureCompression && !getenv("FNV_FORCE_ASTC");
    astc_ok = [dev supportsFamily:MTLGPUFamilyApple2];
    pipeline_cache_open();
    if (!bc_ok && astc_ok) {
        bc_to_astc_init();
        int has_disk = astc_cache_open(getenv("SKYRIM_ROOT"));
        fprintf(stderr, "[metal] BC texture compression: unsupported - using ASTC 4x4 (disk cache: %s)\n",
                has_disk ? "ready" : "live fallback");
    } else {
        fprintf(stderr, "[metal] BC texture compression: %s%s\n", bc_ok ? "supported" : "unsupported",
                bc_ok ? "" : " - DXT/ATI blocks will be decoded on the CPU");
    }
    copts = [MTLCompileOptions new];
    if (@available(macOS 15.0, iOS 18.0, *)) {
        copts.mathMode = MTLMathModeSafe;
    }

    {
        const char *w = getenv("FNV_PREWARM_JOBS");
        char *end = NULL;
        long requested = w ? strtol(w, &end, 10) : 0;
        pthread_mutex_lock(&warm_lock);
        if (w && end != w && !*end && requested > 0)
            warm_pump_max = (int)(requested > 4 ? 4 : requested);
        pthread_mutex_unlock(&warm_lock);
    }
    trace_shaders = getenv("FNV_TRACE_SHADERS") != NULL;
    fprintf(stderr, "[metal] pipelines built synchronously on the frame's thread\n");
    if (bin_write_archive || bin_read_archives.count)
        fprintf(stderr, "[metal] pipeline cache written %s\n",
                bin_batch ? "every pipeline batch (FNV_PIPELINE_CACHE_BATCH)"
                          : "when the game leaves the screen");

    pipe_keep = [NSMutableArray array];
    samp_keep = [NSMutableArray array]; dss_keep = [NSMutableArray array];
    rec_init();
    inflight = dispatch_semaphore_create(3);
    if (!layer) {
        fprintf(stderr, "[metal] %s, offscreen %ux%u -> %ux%u (upscaler=%s, aa=%s)\n",
                dev.name.UTF8String, s->width, s->height, outW, outH,
                fnv_graphics_upscaler() == 1 ? "metalfx" : "bilinear", aa_name());
    }
    dispatch_semaphore_wait(inflight, DISPATCH_TIME_FOREVER);
    return 1;
}
static void d3d_backend_resize_impl(D3DState *s) {
    unsigned outW = fnv_output_width() ? fnv_output_width() : s->width;
    unsigned outH = fnv_output_height() ? fnv_output_height() : s->height;
    fnv_resize_surface(CGSizeMake(outW, outH));
}

void host_pump_events(void) { fnv_wait_active(); }

static void d3d_backend_present_impl(D3DState *s) {
    @autoreleasepool {
        uint64_t present_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#if TARGET_OS_IOS || TARGET_OS_MACCATALYST
        FNVGraphicsSnapshot graphics = fnv_graphics_snapshot();
        int aa = graphics.aa, upscaler = graphics.upscaler;
        refresh_frame_target(present_start, graphics.fps_limit);
#else
        int aa = fnv_graphics_aa(), upscaler = fnv_graphics_upscaler();
        refresh_frame_target(present_start, 60);
#endif
        uint64_t present_thread = 0; pthread_threadid_np(NULL, &present_thread);
        // A frame's compiling happens in its draws, which are over by the time Present is
        // entered. The old baseline was taken here and read again a few lines below, so it
        // measured the inside of Present instead -- which is why a frame that spent 600 ms in
        // newLibraryWithSource reported "compile 0.0". The number was real and about the wrong
        // interval. Taken here against the previous Present's reading, the window is exactly
        // the interval perf_add_interval is about to report.
        { static uint64_t stall_prev, bg_prev;
          uint64_t bg = __atomic_load_n(&compile_bg_ns, __ATOMIC_RELAXED);
          last_frame.compile = stall_ns - stall_prev;             stall_prev = stall_ns;
          last_frame.compile_bg = bg - bg_prev;                   bg_prev = bg; }
        // Same reasoning as the reads below: the wait report hands out deltas since its last
        // call, so it has to be called every frame or a slow frame inherits the quiet ones.
        { extern int host_wait_report(char *, size_t) __attribute__((weak));
          frame_waits[0] = 0;
          if (host_wait_report) host_wait_report(frame_waits, sizeof frame_waits); }
        // Reads are counted in any thread, so this has to be sampled every frame rather than
        // only when one turns out to be slow: otherwise a slow frame is handed every read since
        // the last slow frame and the attribution is worthless.
        { static uint64_t io_ns_prev, io_bytes_prev; static uint32_t io_calls_prev;
          extern void host_io_totals(uint64_t *, uint64_t *, uint32_t *) __attribute__((weak));
          if (host_io_totals) {
              uint64_t ins = 0, ib = 0; uint32_t ic = 0;
              host_io_totals(&ins, &ib, &ic);
              last_frame.io_ns = ins - io_ns_prev; last_frame.io_bytes = ib - io_bytes_prev;
              last_frame.io_calls = ic - io_calls_prev;
              io_ns_prev = ins; io_bytes_prev = ib; io_calls_prev = ic;
          } }
        perf_add_interval(&frame_perf, present_start, perf_thread_cpu_ns(), present_thread);
        uint64_t frame_drawable0 = frame_perf.drawable_ns, frame_inflight0 = frame_perf.inflight_ns;
        end_pass(); ensure_cmd();
        // No submission means no completion callback can release a slot.
        if (!cmd) { fprintf(stderr, "[metal] command buffer unavailable\n"); return; }
        uint64_t drawable_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        id<CAMetalDrawable> drawable = layer ? [layer nextDrawable] : nil;
        frame_perf.drawable_ns += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - drawable_start;
        HTex *bb = host_tex(s->backbuffer);
        NSUInteger outW = drawable ? drawable.texture.width : (fnv_output_width() ? fnv_output_width() : s->width);
        NSUInteger outH = drawable ? drawable.texture.height : (fnv_output_height() ? fnv_output_height() : s->height);
        id<MTLTexture> final_tex = bb ? bb.tex : nil;
        select_postprocess(aa, upscaler);
        if (final_tex && final_tex.sampleCount > 1) final_tex = resolve_to_1x(final_tex);
        if (final_tex && aa == 1) final_tex = run_smaa(final_tex) ?: final_tex;
        else if (final_tex && aa == 2) final_tex = run_fxaa(final_tex) ?: final_tex;
        int do_dump = want_dump(s->frames + 1) || input_take_dump_request();
        int presented_directly = 0;
        if (final_tex && (final_tex.width != outW || final_tex.height != outH) && upscaler == 1) {
            id<MTLTexture> direct = (drawable && !do_dump && !rec_on) ? drawable.texture : nil;
            id<MTLTexture> up = run_metalfx_spatial(final_tex, outW, outH, direct);
            if (up) {
                final_tex = up;
                if (direct && up == direct) presented_directly = 1;
            }
        }
        if (!drawable && final_tex &&
            (final_tex.width != outW || final_tex.height != outH)) {
            if (!linear_out || linear_out_w != outW || linear_out_h != outH) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                              width:outW height:outH mipmapped:NO];
                td.storageMode = MTLStorageModePrivate;
                td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                linear_out = [dev newTextureWithDescriptor:td];
                linear_out_w = outW; linear_out_h = outH;
            }
            if (linear_out) { blit(final_tex, linear_out, 0, 0, 1); final_tex = linear_out; }
        }
        if (final_tex && do_dump) dump_png(final_tex, s->frames + 1);
        if (!cmd) return; // a diagnostic dump may have split the command buffer
        if (drawable && final_tex && !presented_directly) blit(final_tex, drawable.texture, 0, 0, 1);
        if (final_tex) rec_frame(final_tex);
        if (drawable) {
            if (skyrim_frame_needs_duration(target_fps, fnv_display_refresh())) {
                // Use Metal's scheduling rather than sleeping on a VSync surface.
                [cmd presentDrawable:drawable afterMinimumDuration:1.0 / (double)target_fps];
            } else {
                [cmd presentDrawable:drawable];
            }
        }
        dispatch_semaphore_t sem = inflight;
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> b) { perf_gpu_completed(b); dispatch_semaphore_signal(sem); }];
        [cmd commit];
        cmd = nil;
        uint64_t inflight_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        dispatch_semaphore_wait(inflight, DISPATCH_TIME_FOREVER);
        frame_perf.inflight_ns += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - inflight_start;
        uint64_t present_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        frame_perf.present_ns += present_end - present_start;
        frame_perf.presents++;
        uint64_t total_upload = (uint64_t)ring_off + ring_spill_bytes;
        if (total_upload > frame_perf.upload_peak) frame_perf.upload_peak = total_upload;
        last_frame.number = s->frames + 1;
        present_count = s->frames + 1;
        last_frame.present = present_end - present_start;
        last_frame.drawable = frame_perf.drawable_ns - frame_drawable0;
        last_frame.inflight = frame_perf.inflight_ns - frame_inflight0;
        host_import_tick();
        last_frame.upload = total_upload;
        // Draws accumulate before Present is entered, so this frame's count is the difference
        // from where the previous frame left off, not from the top of this function.
        { static uint64_t prev; last_frame.draws = s->draws - prev; prev = s->draws; }
#ifdef RT_CALLTRACE
        last_frame.calls = rt_ct_pos;
        last_frame.thread = present_thread;
#endif
        ring_idx = (ring_idx + 1) % 3; ring_off = 0; ring_spill_bytes = 0;
        last_vs_buffer = nil; last_ps_buffer = nil; last_ring_for_consts = 99;
        // stats
        static uint64_t t0, f0, d0;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (!t0) t0 = now;
        s->frames++;
        { static uint64_t prev_draws; input_frame_draws(s->draws - prev_draws); prev_draws = s->draws; }
        input_script_tick(s->frames);
        if (now - t0 >= 2000000000ull) {
            double sec = (double)(now - t0) / 1e9;
            fprintf(stderr, "[metal] frame %llu: %.1f fps, %.0f draws/frame (%.0f rendered), %lu pipelines, ff-skipped %llu\n",
                    (unsigned long long)s->frames, (double)(s->frames - f0) / sec, (double)(s->draws - d0) / (double)(s->frames - f0),
                    (double)draws_done / (double)(s->frames - f0), (unsigned long)pipe_count, (unsigned long long)ff_skipped);
            perf_report();
            t0 = now; f0 = s->frames; d0 = s->draws; draws_done = 0;
        }
    }
}

// ---- locked public entry points -----------------------------------------------------------------------
void d3d_backend_draw(D3DState *s, uint32_t p, uint32_t a, uint32_t n, int ix, int32_t bv, uint32_t mi, uint32_t nv) { LOCKED_BEGIN d3d_backend_draw_impl(s, p, a, n, ix, bv, mi, nv); LOCKED_END }
void d3d_backend_draw_up(D3DState *s, uint32_t p, uint32_t n, uint32_t vd, uint32_t vs, uint32_t id, uint32_t ifm, uint32_t mi, uint32_t nv) { LOCKED_BEGIN d3d_backend_draw_up_impl(s, p, n, vd, vs, id, ifm, mi, nv); LOCKED_END }
void d3d_backend_clear(D3DState *s, uint32_t c, uint32_t r, uint32_t f, uint32_t col, float z, uint32_t st) { LOCKED_BEGIN d3d_backend_clear_impl(s, c, r, f, col, z, st); LOCKED_END }
void d3d_backend_stretch(D3DState *s, uint32_t a, uint32_t b, uint32_t d, uint32_t e, uint32_t f) { LOCKED_BEGIN d3d_backend_stretch_impl(s, a, b, d, e, f); LOCKED_END }
void d3d_backend_colorfill(D3DState *s, uint32_t a, uint32_t b, uint32_t c) { LOCKED_BEGIN d3d_backend_colorfill_impl(s, a, b, c); LOCKED_END }
void d3d_backend_readback(D3DState *s, uint32_t a, uint32_t b) { LOCKED_BEGIN d3d_backend_readback_impl(s, a, b); LOCKED_END }
void d3d_backend_created(uint32_t o) { LOCKED_BEGIN d3d_backend_created_impl(o); LOCKED_END }
void d3d_backend_dirty(uint32_t o) { LOCKED_BEGIN d3d_backend_dirty_impl(o); LOCKED_END }
void d3d_backend_release(uint32_t o) { LOCKED_BEGIN d3d_backend_release_impl(o); LOCKED_END }
// Headless / non-VSync only. Use a monotonic relative sleep, with EINTR
// handling. Rebase to actual wake time to avoid bursts after a slow frame.
static void pace_60fps(void) {
    if (getenv("FNV_NOVSYNC")) return;
    static _Thread_local uint64_t previous_ns;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t delay = skyrim_frame_delay(previous_ns, now, 60);
    if (delay) {
        struct timespec remaining = {
            (time_t)(delay / 1000000000ull), (long)(delay % 1000000000ull)
        };
        while (nanosleep(&remaining, &remaining) && errno == EINTR) {}
    }
    previous_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}
void d3d_backend_present(D3DState *s) {
    static uint64_t frames;
    ++frames;
    // A capture has to span a whole frame's worth of commands: start it after one present and
    // stop it at the next. The first attempt started it here and stopped it inside
    // present_impl, which runs immediately below -- a window of no commands at all, and the
    // file Xcode got was empty.
    //
    // FNV_GPU_CAPTURE_FRAME picks the frame, because when the thing being looked at appears
    // depends on the script being run. For scripts/capture/bars.script the health and magicka
    // bars are both up from about frame 3900.
    static uint64_t capture_at;
    if (!capture_at) {
        const char *f = getenv("FNV_GPU_CAPTURE_FRAME");
        capture_at = f && *f ? strtoull(f, NULL, 0) : 3900;
    }
    LOCKED_BEGIN d3d_backend_present_impl(s); LOCKED_END
    // Both boundaries sit after the present, because present_impl is where the frame's command
    // buffer is committed, and a scope records what is committed inside it. Closing the scope
    // before the present -- which is what the first two attempts did -- left the frame's own
    // work outside it, and Xcode opened a trace with no commands in it.
    if (frames == capture_at + 1) gpu_capture_end();
    else if (frames == capture_at) gpu_capture_begin();
    // Avoid software sleep fighting hardware VSync on 60 Hz panels; only pace when headless/non-vsync.
#if TARGET_OS_OSX
    if (!layer || !layer.displaySyncEnabled) pace_60fps();
#else
    // iOS/iPadOS CAMetalLayer always presents in step with the display, so there is no
    // displaySyncEnabled to consult and no frame pacing to do by hand.
    if (!layer) pace_60fps();
#endif
    host_pump_events();
}
void d3d_backend_resize(D3DState *s) { LOCKED_BEGIN d3d_backend_resize_impl(s); LOCKED_END }
