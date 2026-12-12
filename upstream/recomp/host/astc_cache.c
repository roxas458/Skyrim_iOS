#include "astc_cache.h"
#include "bc_to_astc.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <zlib.h>

#define ASTC_CACHE_MAGIC "FNVASTC1"
#define ASTC_CACHE_VERSION 1u
#define ASTC_MIN_FREE_BYTES (4500ULL * 1024ULL * 1024ULL)
#define ASTC_MIN_FREE_ENV "FNV_ASTC_MIN_FREE_MB"

typedef struct {
    char magic[8];
    uint32_t version;
    uint32_t flags;
    uint64_t fingerprint;
    uint64_t entry_count;
    uint64_t table_offset;
    uint64_t table_slots;
    uint64_t reserved[2];
} AstcCacheHeader;

typedef struct {
    uint64_t h0;
    uint64_t h1;
    uint64_t data_offset;
    uint32_t data_size;
    uint32_t reserved;
} AstcCacheSlot;

// ---- Runtime read-only cache handle -------------------------------------------------------------

static pthread_rwlock_t g_cache_lock = PTHREAD_RWLOCK_INITIALIZER;
static int g_cache_fd = -1;
static AstcCacheSlot *g_cache_slots = NULL;
static uint64_t g_cache_mask = 0;
static uint64_t g_cache_hits = 0;
static uint64_t g_cache_misses = 0;

// ---- Fast 128-bit mip content hash --------------------------------------------------------------

static inline uint64_t rotl64(uint64_t x, int k) {
    return (x << k) | (x >> (64 - k));
}

static inline uint64_t splitmix64(uint64_t x) {
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

static inline void hash_feed_bytes(uint64_t *s0, uint64_t *s1, const uint8_t *p, size_t len) {
    uint64_t a = *s0, b = *s1;
    while (len >= 8) {
        uint64_t w;
        memcpy(&w, p, 8);
        a = splitmix64(a ^ w);
        b = rotl64(b ^ w, 29) * 0x9E3779B185EBCA87ULL;
        p += 8;
        len -= 8;
    }
    if (len > 0) {
        uint64_t w = 0;
        memcpy(&w, p, len);
        a = splitmix64(a ^ w);
        b = rotl64(b ^ w, 29) * 0x9E3779B185EBCA87ULL;
    }
    *s0 = a;
    *s1 = b;
}

static void hash_bc_level(int bc, uint32_t w, uint32_t h, const uint8_t *src, uint32_t pitch, uint64_t *out0, uint64_t *out1) {
    uint32_t bw = (w + 3u) / 4u;
    uint32_t bh = (h + 3u) / 4u;
    uint32_t blk_sz = (bc == 1 || bc == 4) ? 8u : 16u;
    uint32_t row_bytes = bw * blk_sz;

    uint64_t s0 = splitmix64(((uint64_t)(uint32_t)bc << 48) ^ ((uint64_t)w << 24) ^ (uint64_t)h ^ 0xA57C112233445566ULL);
    uint64_t s1 = splitmix64(((uint64_t)h << 32) ^ ((uint64_t)w << 8) ^ (uint64_t)(uint32_t)bc ^ 0x5A7C998877665544ULL);
    if (pitch == row_bytes) {
        hash_feed_bytes(&s0, &s1, src, (size_t)bh * row_bytes);
    } else {
        for (uint32_t by = 0; by < bh; by++) {
            hash_feed_bytes(&s0, &s1, src + (size_t)by * pitch, row_bytes);
        }
    }
    s0 = splitmix64(s0 ^ s1);
    s1 = splitmix64(s1 ^ rotl64(s0, 17));
    if ((s0 | s1) == 0ULL) s0 = 1ULL;
    *out0 = s0;
    *out1 = s1;
}

// ---- BSA directory / fingerprint helpers --------------------------------------------------------

typedef struct {
    char *name;
    uint64_t size;
} BsaEntry;

static int cmp_bsa_entry(const void *pa, const void *pb) {
    const BsaEntry *a = (const BsaEntry *)pa;
    const BsaEntry *b = (const BsaEntry *)pb;
    return strcasecmp(a->name, b->name);
}

static int ends_with_ci(const char *s, const char *suffix) {
    size_t ls = strlen(s), lf = strlen(suffix);
    return ls >= lf && strcasecmp(s + (ls - lf), suffix) == 0;
}

static int find_child_ci(const char *dir_path, const char *target_name, char *out_path, size_t cap) {
    DIR *d = opendir(dir_path);
    if (!d) return 0;
    struct dirent *de;
    int found = 0;
    while ((de = readdir(d)) != NULL) {
        if (strcasecmp(de->d_name, target_name) == 0) {
            snprintf(out_path, cap, "%s/%s", dir_path, de->d_name);
            found = 1;
            break;
        }
    }
    closedir(d);
    return found;
}

static int collect_bsas(const char *game_root, char *data_dir_out, size_t data_dir_cap,
                        BsaEntry **entries_out, size_t *count_out, uint64_t *fingerprint_out) {
    char data_dir[1024];
    if (!find_child_ci(game_root, "Data", data_dir, sizeof(data_dir))) return 0;
    if (data_dir_out && data_dir_cap) snprintf(data_dir_out, data_dir_cap, "%s", data_dir);

    DIR *d = opendir(data_dir);
    if (!d) return 0;

    BsaEntry *arr = NULL;
    size_t cap = 0, n = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        if (!ends_with_ci(de->d_name, ".bsa")) continue;
        char full[1280];
        snprintf(full, sizeof(full), "%s/%s", data_dir, de->d_name);
        struct stat st;
        if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if (n == cap) {
            cap = cap ? cap * 2 : 16;
            BsaEntry *tmp = realloc(arr, cap * sizeof(*arr));
            if (!tmp) {
                for (size_t i = 0; i < n; i++) free(arr[i].name);
                free(arr);
                closedir(d);
                return 0;
            }
            arr = tmp;
        }
        arr[n].name = strdup(de->d_name);
        if (!arr[n].name) {
            for (size_t i = 0; i < n; i++) free(arr[i].name);
            free(arr);
            closedir(d);
            return 0;
        }
        arr[n].size = (uint64_t)st.st_size;
        n++;
    }
    closedir(d);

    if (n > 1) qsort(arr, n, sizeof(*arr), cmp_bsa_entry);

    uint64_t fp = 0xCBF29CE484222325ULL;
    for (size_t i = 0; i < n; i++) {
        for (const char *p = arr[i].name; *p; p++) {
            fp ^= (uint64_t)(uint8_t)tolower((unsigned char)*p);
            fp *= 0x100000001B3ULL;
        }
        fp ^= arr[i].size;
        fp = splitmix64(fp);
    }
    if (fp == 0ULL) fp = 1ULL;
    if (fingerprint_out) *fingerprint_out = fp;

    if (entries_out) {
        *entries_out = arr;
        if (count_out) *count_out = n;
    } else {
        for (size_t i = 0; i < n; i++) free(arr[i].name);
        free(arr);
        if (count_out) *count_out = n;
    }
    return 1;
}

static void free_bsas(BsaEntry *arr, size_t n) {
    for (size_t i = 0; i < n; i++) free(arr[i].name);
    free(arr);
}

static void cache_paths(const char *game_root, char *user_dir, size_t ucap, char *cache_path, size_t ccap, char *tmp_path, size_t tcap) {
    if (user_dir && ucap) snprintf(user_dir, ucap, "%s/UserDocuments", game_root);
    if (cache_path && ccap) snprintf(cache_path, ccap, "%s/UserDocuments/textures_astc.cache", game_root);
    if (tmp_path && tcap) snprintf(tmp_path, tcap, "%s/UserDocuments/textures_astc.cache.tmp", game_root);
}

int astc_cache_has_bsa_textures(const char *game_root) {
    if (!game_root || !*game_root) return 0;
    size_t n = 0;
    if (!collect_bsas(game_root, NULL, 0, NULL, &n, NULL)) return 0;
    return n > 0;
}

static int validate_header(int fd, uint64_t expected_fp, AstcCacheHeader *hdr_out, uint64_t *file_size_out) {
    struct stat st;
    if (fstat(fd, &st) != 0 || (uint64_t)st.st_size < sizeof(AstcCacheHeader)) return 0;
    AstcCacheHeader hdr;
    if (pread(fd, &hdr, sizeof(hdr), 0) != (ssize_t)sizeof(hdr)) return 0;
    if (memcmp(hdr.magic, ASTC_CACHE_MAGIC, 8) != 0) return 0;
    if (hdr.version != ASTC_CACHE_VERSION) return 0;
    if (expected_fp && hdr.fingerprint != expected_fp) return 0;
    if (hdr.table_slots == 0 || (hdr.table_slots & (hdr.table_slots - 1)) != 0) return 0;
    if (hdr.entry_count >= hdr.table_slots) return 0;
    if (hdr.table_offset < sizeof(AstcCacheHeader)) return 0;
    if (hdr.table_slots > (UINT64_MAX - hdr.table_offset) / sizeof(AstcCacheSlot)) return 0;
    if (hdr.table_offset + hdr.table_slots * sizeof(AstcCacheSlot) > (uint64_t)st.st_size) return 0;
    if (hdr_out) *hdr_out = hdr;
    if (file_size_out) *file_size_out = (uint64_t)st.st_size;
    return 1;
}

int astc_cache_is_ready(const char *game_root) {
    if (!game_root || !*game_root) return 0;
    uint64_t fp = 0;
    size_t n = 0;
    if (!collect_bsas(game_root, NULL, 0, NULL, &n, &fp) || n == 0) return 0;
    char cache_path[1280];
    cache_paths(game_root, NULL, 0, cache_path, sizeof(cache_path), NULL, 0);
    int fd = open(cache_path, O_RDONLY);
    if (fd < 0) return 0;
    int ok = validate_header(fd, fp, NULL, NULL);
    close(fd);
    return ok;
}

// ---- Runtime Open / Lookup / Close --------------------------------------------------------------

void astc_cache_close(void) {
    pthread_rwlock_wrlock(&g_cache_lock);
    if (g_cache_fd >= 0) {
        close(g_cache_fd);
        g_cache_fd = -1;
    }
    free(g_cache_slots);
    g_cache_slots = NULL;
    g_cache_mask = 0;
    pthread_rwlock_unlock(&g_cache_lock);
}

int astc_cache_open(const char *game_root) {
    astc_cache_close();
    if (!game_root || !*game_root) return 0;
    uint64_t fp = 0;
    size_t n = 0;
    if (!collect_bsas(game_root, NULL, 0, NULL, &n, &fp) || n == 0) return 0;

    char cache_path[1280];
    cache_paths(game_root, NULL, 0, cache_path, sizeof(cache_path), NULL, 0);
    int fd = open(cache_path, O_RDONLY);
    if (fd < 0) return 0;

    AstcCacheHeader hdr;
    if (!validate_header(fd, fp, &hdr, NULL)) {
        close(fd);
        return 0;
    }

    size_t table_bytes = (size_t)(hdr.table_slots * sizeof(AstcCacheSlot));
    AstcCacheSlot *slots = malloc(table_bytes);
    if (!slots) {
        close(fd);
        return 0;
    }
    size_t off = 0;
    while (off < table_bytes) {
        ssize_t r = pread(fd, (uint8_t *)slots + off, table_bytes - off, (off_t)(hdr.table_offset + off));
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            free(slots);
            close(fd);
            return 0;
        }
        off += (size_t)r;
    }

    pthread_rwlock_wrlock(&g_cache_lock);
    g_cache_fd = fd;
    g_cache_slots = slots;
    g_cache_mask = hdr.table_slots - 1ULL;
    __atomic_store_n(&g_cache_hits, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_cache_misses, 0, __ATOMIC_RELAXED);
    pthread_rwlock_unlock(&g_cache_lock);
    fprintf(stderr, "[metal] ASTC disk cache opened (%llu mips indexed, %.1f MB index)\n",
            (unsigned long long)hdr.entry_count, (double)table_bytes / (1024.0 * 1024.0));
    return 1;
}

int astc_cache_lookup(int bc, const uint8_t *src, uint32_t pitch, uint32_t w, uint32_t h, uint8_t *dst, size_t dst_size) {
    if (!src || !dst || bc < 1 || bc > 5 || w == 0 || h == 0) return 0;

    pthread_rwlock_rdlock(&g_cache_lock);
    if (g_cache_fd < 0 || !g_cache_slots || !g_cache_mask) {
        pthread_rwlock_unlock(&g_cache_lock);
        return 0;
    }

    uint64_t h0, h1;
    hash_bc_level(bc, w, h, src, pitch, &h0, &h1);

    uint64_t idx = h0 & g_cache_mask;
    const AstcCacheSlot *hit = NULL;
    // A damaged index can lose every empty sentinel. A miss must terminate.
    for (uint64_t probes = 0; probes <= g_cache_mask; probes++) {
        const AstcCacheSlot *s = &g_cache_slots[idx];
        if ((s->h0 | s->h1) == 0ULL) break;
        if (s->h0 == h0 && s->h1 == h1) {
            hit = s;
            break;
        }
        idx = (idx + 1ULL) & g_cache_mask;
    }

    int ok = 0;
    if (hit && hit->data_size == dst_size) {
        size_t off = 0;
        while (off < dst_size) {
            ssize_t r = pread(g_cache_fd, dst + off, dst_size - off, (off_t)(hit->data_offset + off));
            if (r <= 0) {
                if (r < 0 && errno == EINTR) continue;
                break;
            }
            off += (size_t)r;
        }
        if (off == dst_size) ok = 1;
    }
    pthread_rwlock_unlock(&g_cache_lock);

    if (ok) __atomic_fetch_add(&g_cache_hits, 1, __ATOMIC_RELAXED);
    else __atomic_fetch_add(&g_cache_misses, 1, __ATOMIC_RELAXED);
    return ok;
}

void astc_cache_stats(uint64_t *hits, uint64_t *misses) {
    if (hits) *hits = __atomic_load_n(&g_cache_hits, __ATOMIC_RELAXED);
    if (misses) *misses = __atomic_load_n(&g_cache_misses, __ATOMIC_RELAXED);
}

// ---- Persistent 4-thread worker pool for large mips during build --------------------------------

#define BUILD_WORKERS 4

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv_job;
    pthread_cond_t cv_done;
    int shutdown;
    uint32_t active_gen;
    int workers_busy;

    int bc;
    const uint8_t *src;
    uint32_t pitch;
    uint32_t w;
    uint32_t bh;
    uint32_t next_by;
    uint8_t *dst;
    uint32_t bw;
} BuildPool;

static void *pool_worker(void *arg) {
    BuildPool *p = (BuildPool *)arg;
    uint32_t seen_gen = 0;
    pthread_mutex_lock(&p->mu);
    for (;;) {
        while (!p->shutdown && p->active_gen == seen_gen) {
            pthread_cond_wait(&p->cv_job, &p->mu);
        }
        if (p->shutdown) break;
        seen_gen = p->active_gen;
        p->workers_busy++;
        uint32_t blk_sz = (p->bc == 1 || p->bc == 4) ? 8u : 16u;

        for (;;) {
            uint32_t by0 = p->next_by;
            if (by0 >= p->bh) break;
            uint32_t by1 = by0 + 16u;
            if (by1 > p->bh) by1 = p->bh;
            p->next_by = by1;
            int bc = p->bc;
            const uint8_t *src = p->src;
            uint32_t pitch = p->pitch;
            uint32_t bw = p->bw;
            uint8_t *dst = p->dst;
            pthread_mutex_unlock(&p->mu);

            for (uint32_t by = by0; by < by1; by++) {
                const uint8_t *srow = src + (size_t)by * pitch;
                uint8_t *drow = dst + (size_t)by * bw * 16u;
                for (uint32_t bx = 0; bx < bw; bx++) {
                    bc_to_astc_block(bc, srow + (size_t)bx * blk_sz, drow + (size_t)bx * 16u);
                }
            }

            pthread_mutex_lock(&p->mu);
        }

        p->workers_busy--;
        if (p->workers_busy == 0) pthread_cond_signal(&p->cv_done);
    }
    pthread_mutex_unlock(&p->mu);
    return NULL;
}

static void transcode_level_parallel(BuildPool *pool, int bc, const uint8_t *src, uint32_t pitch,
                                     uint32_t w, uint32_t h, uint8_t *dst) {
    uint32_t bw = (w + 3u) / 4u;
    uint32_t bh = (h + 3u) / 4u;
    if (!pool || bh < 32u) {
        bc_to_astc_level(bc, src, pitch, w, h, dst);
        return;
    }
    pthread_mutex_lock(&pool->mu);
    pool->bc = bc;
    pool->src = src;
    pool->pitch = pitch;
    pool->w = w;
    pool->bh = bh;
    pool->bw = bw;
    pool->next_by = 0;
    pool->dst = dst;
    pool->active_gen++;
    pthread_cond_broadcast(&pool->cv_job);
    while (pool->next_by < pool->bh || pool->workers_busy > 0) {
        pthread_cond_wait(&pool->cv_done, &pool->mu);
    }
    pthread_mutex_unlock(&pool->mu);
}

// ---- Dynamic open-addressing hash table for builder deduplication -------------------------------

typedef struct {
    AstcCacheSlot *slots;
    size_t cap; // power of 2
    size_t count;
} BuildMap;

static int map_init(BuildMap *m, size_t initial_cap) {
    m->cap = initial_cap;
    m->count = 0;
    m->slots = calloc(m->cap, sizeof(*m->slots));
    return m->slots != NULL;
}

static void map_free(BuildMap *m) {
    free(m->slots);
    m->slots = NULL;
    m->cap = m->count = 0;
}

static int map_find(const BuildMap *m, uint64_t h0, uint64_t h1) {
    size_t mask = m->cap - 1u;
    size_t idx = (size_t)h0 & mask;
    for (;;) {
        const AstcCacheSlot *s = &m->slots[idx];
        if ((s->h0 | s->h1) == 0ULL) return 0;
        if (s->h0 == h0 && s->h1 == h1) return 1;
        idx = (idx + 1u) & mask;
    }
}

static int map_insert(BuildMap *m, uint64_t h0, uint64_t h1, uint64_t data_offset, uint32_t data_size) {
    if ((m->count + 1u) * 2u > m->cap) {
        size_t ncap = m->cap * 2u;
        AstcCacheSlot *nslots = calloc(ncap, sizeof(*nslots));
        if (!nslots) return 0;
        size_t nmask = ncap - 1u;
        for (size_t i = 0; i < m->cap; i++) {
            const AstcCacheSlot *old = &m->slots[i];
            if ((old->h0 | old->h1) == 0ULL) continue;
            size_t idx = (size_t)old->h0 & nmask;
            while ((nslots[idx].h0 | nslots[idx].h1) != 0ULL) idx = (idx + 1u) & nmask;
            nslots[idx] = *old;
        }
        free(m->slots);
        m->slots = nslots;
        m->cap = ncap;
    }
    size_t mask = m->cap - 1u;
    size_t idx = (size_t)h0 & mask;
    while ((m->slots[idx].h0 | m->slots[idx].h1) != 0ULL) {
        if (m->slots[idx].h0 == h0 && m->slots[idx].h1 == h1) return 1;
        idx = (idx + 1u) & mask;
    }
    m->slots[idx].h0 = h0;
    m->slots[idx].h1 = h1;
    m->slots[idx].data_offset = data_offset;
    m->slots[idx].data_size = data_size;
    m->slots[idx].reserved = 0;
    m->count++;
    return 1;
}

// ---- DDS & BSA v104 parser ----------------------------------------------------------------------

static inline uint32_t rd32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return v;
}

static inline uint64_t rd64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return v;
}

static int dds_bc_code(uint32_t fourcc) {
    if (fourcc == 0x31545844u) return 1; // DXT1
    if (fourcc == 0x32545844u || fourcc == 0x33545844u) return 2; // DXT2 / DXT3
    if (fourcc == 0x34545844u || fourcc == 0x35545844u) return 3; // DXT4 / DXT5
    if (fourcc == 0x31495441u) return 4; // ATI1
    if (fourcc == 0x32495441u) return 5; // ATI2
    return 0;
}

typedef struct {
    FILE *fp;
    uint64_t write_offset;
    BuildMap *map;
    BuildPool *pool;
    uint8_t *astc_buf;
    size_t astc_cap;
    char err[256];
} BuildWriter;

static int process_dds_bytes(BuildWriter *bw_ctx, const uint8_t *dds, size_t len) {
    if (len < 128u || memcmp(dds, "DDS ", 4) != 0) return 1; // skip non-DDS
    if (rd32(dds + 4) != 124u) return 1;
    uint32_t height = rd32(dds + 12);
    uint32_t width = rd32(dds + 16);
    uint32_t mip_count = rd32(dds + 28);
    if (mip_count == 0) mip_count = 1;
    if (!width || !height || width > 16384 || height > 16384 || mip_count > 15) return 1;
    uint32_t pf_flags = rd32(dds + 80);
    if ((pf_flags & 0x4u) == 0) return 1; // not FourCC
    uint32_t fourcc = rd32(dds + 84);
    int bc = dds_bc_code(fourcc);
    if (!bc) return 1;

    uint32_t caps2 = rd32(dds + 112);
    uint32_t faces = (caps2 & 0x200u) ? 6u : 1u; // DDSCAPS2_CUBEMAP

    size_t pos = 128u;
    if (fourcc == 0x30315844u) { // DX10 header (not standard Skyrim 2011, ignore cleanly)
        return 1;
    }

    uint32_t blk_sz = (bc == 1 || bc == 4) ? 8u : 16u;
    for (uint32_t face = 0; face < faces; face++) {
        uint32_t mw = width, mh = height;
        for (uint32_t mip = 0; mip < mip_count; mip++) {
            uint32_t bw = (mw + 3u) / 4u;
            uint32_t bh = (mh + 3u) / 4u;
            uint32_t pitch = bw * blk_sz;
            size_t src_sz = (size_t)pitch * bh;
            if (pos + src_sz > len) break;

            uint64_t h0, h1;
            hash_bc_level(bc, mw, mh, dds + pos, pitch, &h0, &h1);
            if (!map_find(bw_ctx->map, h0, h1)) {
                size_t dst_sz = (size_t)bw * bh * 16u;
                if (dst_sz > bw_ctx->astc_cap) {
                    size_t ncap = dst_sz;
                    uint8_t *nbuf = realloc(bw_ctx->astc_buf, ncap);
                    if (!nbuf) {
                        snprintf(bw_ctx->err, sizeof(bw_ctx->err), "Insufficient memory while optimizing textures.");
                        return 0;
                    }
                    bw_ctx->astc_buf = nbuf;
                    bw_ctx->astc_cap = ncap;
                }
                transcode_level_parallel(bw_ctx->pool, bc, dds + pos, pitch, mw, mh, bw_ctx->astc_buf);
                if (fwrite(bw_ctx->astc_buf, 1, dst_sz, bw_ctx->fp) != dst_sz) {
                    snprintf(bw_ctx->err, sizeof(bw_ctx->err), "Could not write ASTC cache (%s).", strerror(errno));
                    return 0;
                }
                if (!map_insert(bw_ctx->map, h0, h1, bw_ctx->write_offset, (uint32_t)dst_sz)) {
                    snprintf(bw_ctx->err, sizeof(bw_ctx->err), "Insufficient memory for ASTC cache index.");
                    return 0;
                }
                bw_ctx->write_offset += dst_sz;
            }
            pos += src_sz;
            mw = mw > 1u ? mw >> 1 : 1u;
            mh = mh > 1u ? mh >> 1 : 1u;
        }
    }
    return 1;
}

typedef struct {
    uint64_t offset;
    uint32_t size;
    char *name;
} BsaFileRec;

static int collect_bsa_dds_records(FILE *fp, BsaFileRec **recs_out, size_t *count_out, int *default_compressed_out, uint32_t *flags_out) {
    uint8_t hdr[36];
    if (fseeko(fp, 0, SEEK_SET) != 0 || fread(hdr, 1, 36, fp) != 36) return 0;
    if (memcmp(hdr, "BSA\0", 4) != 0) return 0;
    uint32_t ver = rd32(hdr + 4);
    if (ver != 103u && ver != 104u) return 0; // Skyrim 2011 uses BSA v104

    uint32_t offset = rd32(hdr + 8);
    uint32_t archive_flags = rd32(hdr + 12);
    uint32_t folder_count = rd32(hdr + 16);
    uint32_t file_count = rd32(hdr + 20);
    uint32_t total_file_names_len = rd32(hdr + 28);

    if (folder_count > 1000000u || file_count > 2000000u || total_file_names_len > 128u * 1024u * 1024u) return 0;
    if (fseeko(fp, (off_t)offset, SEEK_SET) != 0) return 0;

    uint32_t *folder_file_counts = calloc(folder_count ? folder_count : 1u, sizeof(uint32_t));
    if (!folder_file_counts) return 0;
    for (uint32_t i = 0; i < folder_count; i++) {
        uint8_t frec[16];
        if (fread(frec, 1, 16, fp) != 16) {
            free(folder_file_counts);
            return 0;
        }
        folder_file_counts[i] = rd32(frec + 8);
    }

    size_t rec_cap = 1024, rec_n = 0;
    BsaFileRec *recs = malloc(rec_cap * sizeof(*recs));
    uint32_t *raw_sizes = calloc(file_count ? file_count : 1u, sizeof(uint32_t));
    uint64_t *raw_offsets = calloc(file_count ? file_count : 1u, sizeof(uint64_t));
    if (!recs || !raw_sizes || !raw_offsets) {
        free(folder_file_counts);
        free(recs);
        free(raw_sizes);
        free(raw_offsets);
        return 0;
    }

    uint32_t parsed_files = 0;
    for (uint32_t i = 0; i < folder_count; i++) {
        if (archive_flags & 0x1u) { // has folder names
            uint8_t nlen = 0;
            if (fread(&nlen, 1, 1, fp) != 1 || fseeko(fp, nlen, SEEK_CUR) != 0) {
                parsed_files = UINT32_MAX;
                break;
            }
        }
        uint32_t cnt = folder_file_counts[i];
        for (uint32_t j = 0; j < cnt; j++) {
            uint8_t fbuf[16];
            if (fread(fbuf, 1, 16, fp) != 16 || parsed_files >= file_count) {
                parsed_files = UINT32_MAX;
                break;
            }
            raw_sizes[parsed_files] = rd32(fbuf + 8);
            raw_offsets[parsed_files] = rd32(fbuf + 12);
            parsed_files++;
        }
        if (parsed_files == UINT32_MAX) break;
    }
    free(folder_file_counts);

    if (parsed_files != file_count) {
        free(recs);
        free(raw_sizes);
        free(raw_offsets);
        return 0;
    }

    char *names = malloc(total_file_names_len ? total_file_names_len : 1u);
    if (!names || (total_file_names_len && fread(names, 1, total_file_names_len, fp) != total_file_names_len)) {
        free(names);
        free(recs);
        free(raw_sizes);
        free(raw_offsets);
        return 0;
    }

    size_t npos = 0;
    for (uint32_t i = 0; i < file_count; i++) {
        const char *fname = (archive_flags & 0x2u) && npos < total_file_names_len ? (names + npos) : "";
        size_t slen = (archive_flags & 0x2u) && npos < total_file_names_len ? strnlen(fname, total_file_names_len - npos) : 0;
        if (archive_flags & 0x2u) {
            if (npos + slen >= total_file_names_len) goto invalid_records;
            npos += slen + 1u;
        }

        // If archive has file names, filter cleanly to .dds files. Otherwise inspect records anyway.
        if (fname[0] && !ends_with_ci(fname, ".dds")) continue;
        if (rec_n == rec_cap) {
            rec_cap *= 2u;
            BsaFileRec *tmp = realloc(recs, rec_cap * sizeof(*recs));
            if (!tmp) goto invalid_records;
            recs = tmp;
        }
        recs[rec_n].offset = raw_offsets[i];
        recs[rec_n].size = raw_sizes[i];
        recs[rec_n].name = fname[0] ? strdup(fname) : strdup("texture.dds");
        if (!recs[rec_n].name) goto invalid_records;
        rec_n++;
    }

    free(names);
    free(raw_sizes);
    free(raw_offsets);
    *recs_out = recs;
    *count_out = rec_n;
    *default_compressed_out = (archive_flags & 0x4u) != 0;
    *flags_out = archive_flags;
    return 1;

invalid_records:
    for (size_t i = 0; i < rec_n; i++) free(recs[i].name);
    free(recs);
    free(names);
    free(raw_sizes);
    free(raw_offsets);
    return 0;
}

typedef struct {
    char **paths;
    size_t count;
    size_t cap;
} FileList;

static void scan_loose_dds(const char *dir_path, FileList *fl) {
    DIR *d = opendir(dir_path);
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        char full[1280];
        int written = snprintf(full, sizeof(full), "%s/%s", dir_path, de->d_name);
        if (written < 0 || (size_t)written >= sizeof full) continue;
        struct stat st;
        if (lstat(full, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            scan_loose_dds(full, fl);
        } else if (S_ISREG(st.st_mode) && ends_with_ci(de->d_name, ".dds")) {
            if (fl->count == fl->cap) {
                size_t cap = fl->cap ? fl->cap * 2u : 64u;
                char **tmp = realloc(fl->paths, cap * sizeof(*fl->paths));
                if (!tmp) continue;
                fl->paths = tmp;
                fl->cap = cap;
            }
            char *path = strdup(full);
            if (path) fl->paths[fl->count++] = path;
        }
    }
    closedir(d);
}

int astc_cache_build(const char *game_root,
                     volatile int *cancel_flag,
                     FNVAstcProgressFn progress_cb,
                     void *ctx,
                     char *err_buf,
                     size_t err_cap) {
    bc_to_astc_init();
    if (!game_root || !*game_root) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "Game directory is missing.");
        return 0;
    }

    char data_dir[1024];
    BsaEntry *bsas = NULL;
    size_t n_bsas = 0;
    uint64_t fp = 0;
    if (!collect_bsas(game_root, data_dir, sizeof(data_dir), &bsas, &n_bsas, &fp) || n_bsas == 0) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "No BSA archives found in Data.");
        return 0;
    }

    char user_dir[1280], cache_path[1280], tmp_path[1280];
    cache_paths(game_root, user_dir, sizeof(user_dir), cache_path, sizeof(cache_path), tmp_path, sizeof(tmp_path));
    mkdir(user_dir, 0755);

    // Free space check so we never fill the user's storage mid-build.
    struct statvfs vfs;
    if (statvfs(user_dir, &vfs) == 0) {
        uint64_t avail = (uint64_t)vfs.f_bavail * (uint64_t)vfs.f_frsize;
        uint64_t need = ASTC_MIN_FREE_BYTES;
        const char *env_min = getenv(ASTC_MIN_FREE_ENV);
        if (env_min && *env_min) need = (uint64_t)atoll(env_min) * 1024ULL * 1024ULL;
        if (avail < need) {
            if (err_buf && err_cap) {
                snprintf(err_buf, err_cap,
                         "Not enough free storage to optimize textures (need %.1f GB, have %.1f GB).",
                         (double)need / (1024.0 * 1024.0 * 1024.0),
                         (double)avail / (1024.0 * 1024.0 * 1024.0));
            }
            free_bsas(bsas, n_bsas);
            return 0;
        }
    }

    // Parse all BSA DDS indexes first so we know exact total progress count.
    typedef struct {
        FILE *fp;
        BsaFileRec *recs;
        size_t count;
        int def_comp;
        uint32_t flags;
        char *bsa_name;
    } OpenBsa;

    OpenBsa *open_bsas = calloc(n_bsas, sizeof(*open_bsas));
    if (!open_bsas) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "Unable to allocate archive list.");
        free_bsas(bsas, n_bsas);
        return 0;
    }
    uint32_t total_dds = 0;
    for (size_t i = 0; i < n_bsas; i++) {
        char bsa_path[1280];
        snprintf(bsa_path, sizeof(bsa_path), "%s/%s", data_dir, bsas[i].name);
        FILE *bf = fopen(bsa_path, "rb");
        if (!bf) continue;
        if (collect_bsa_dds_records(bf, &open_bsas[i].recs, &open_bsas[i].count,
                                    &open_bsas[i].def_comp, &open_bsas[i].flags)) {
            open_bsas[i].fp = bf;
            open_bsas[i].bsa_name = bsas[i].name;
            total_dds += (uint32_t)open_bsas[i].count;
        } else {
            fclose(bf);
        }
    }

    FileList loose = {0};
    char textures_dir[1280];
    if (find_child_ci(data_dir, "Textures", textures_dir, sizeof(textures_dir))) {
        scan_loose_dds(textures_dir, &loose);
        total_dds += (uint32_t)loose.count;
    }

    FILE *out = fopen(tmp_path, "w+b");
    if (!out) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "Could not create %s (%s).", tmp_path, strerror(errno));
        for (size_t i = 0; i < n_bsas; i++) {
            if (open_bsas[i].fp) fclose(open_bsas[i].fp);
            for (size_t j = 0; j < open_bsas[i].count; j++) free(open_bsas[i].recs[j].name);
            free(open_bsas[i].recs);
        }
        free(open_bsas);
        for (size_t i = 0; i < loose.count; i++) free(loose.paths[i]);
        free(loose.paths);
        free_bsas(bsas, n_bsas);
        return 0;
    }

    AstcCacheHeader hdr;
    memset(&hdr, 0, sizeof(hdr));
    if (fwrite(&hdr, 1, sizeof(hdr), out) != sizeof(hdr)) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "Write failed (%s).", strerror(errno));
        fclose(out);
        unlink(tmp_path);
        for (size_t i = 0; i < n_bsas; i++) {
            if (open_bsas[i].fp) fclose(open_bsas[i].fp);
            for (size_t j = 0; j < open_bsas[i].count; j++) free(open_bsas[i].recs[j].name);
            free(open_bsas[i].recs);
        }
        free(open_bsas);
        for (size_t i = 0; i < loose.count; i++) free(loose.paths[i]);
        free(loose.paths);
        free_bsas(bsas, n_bsas);
        return 0;
    }

    BuildMap map;
    if (!map_init(&map, 65536)) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "Out of host address space allocating index.");
        fclose(out);
        unlink(tmp_path);
        for (size_t i = 0; i < n_bsas; i++) {
            if (open_bsas[i].fp) fclose(open_bsas[i].fp);
            for (size_t j = 0; j < open_bsas[i].count; j++) free(open_bsas[i].recs[j].name);
            free(open_bsas[i].recs);
        }
        free(open_bsas);
        for (size_t i = 0; i < loose.count; i++) free(loose.paths[i]);
        free(loose.paths);
        free_bsas(bsas, n_bsas);
        return 0;
    }

    BuildPool pool;
    memset(&pool, 0, sizeof(pool));
    pthread_mutex_init(&pool.mu, NULL);
    pthread_cond_init(&pool.cv_job, NULL);
    pthread_cond_init(&pool.cv_done, NULL);
    pthread_t workers[BUILD_WORKERS];
    int worker_count = 0;
    while (worker_count < BUILD_WORKERS) {
        if (pthread_create(&workers[worker_count], NULL, pool_worker, &pool) != 0) break;
        worker_count++;
    }

    BuildWriter bw = {0};
    bw.fp = out;
    bw.write_offset = sizeof(AstcCacheHeader);
    bw.map = &map;
    // With no workers a condition wait would never finish. The scalar path
    // produces the same blocks and can still honor cancellation between files.
    bw.pool = worker_count ? &pool : NULL;

    uint8_t *raw_buf = NULL, *uncomp_buf = NULL;
    size_t raw_cap = 0, uncomp_cap = 0;
    uint32_t done_dds = 0;
    int ok = 1;

    for (size_t bi = 0; bi < n_bsas && ok; bi++) {
        OpenBsa *b = &open_bsas[bi];
        if (!b->fp) continue;
        for (size_t ri = 0; ri < b->count; ri++) {
            if (cancel_flag && __atomic_load_n(cancel_flag, __ATOMIC_RELAXED)) {
                snprintf(bw.err, sizeof(bw.err), "Cancelled.");
                ok = 0;
                break;
            }
            const BsaFileRec *r = &b->recs[ri];
            uint32_t disk_sz = r->size & 0x3FFFFFFFu;
            int is_comp = b->def_comp ^ ((r->size & (1u << 30)) != 0);
            if (disk_sz == 0 || disk_sz > 64u * 1024u * 1024u) {
                done_dds++;
                continue;
            }
            if (disk_sz > raw_cap) {
                uint8_t *nb = realloc(raw_buf, disk_sz);
                if (!nb) {
                    snprintf(bw.err, sizeof(bw.err), "Insufficient memory reading BSA.");
                    ok = 0;
                    break;
                }
                raw_buf = nb;
                raw_cap = disk_sz;
            }
            if (fseeko(b->fp, (off_t)r->offset, SEEK_SET) != 0 || fread(raw_buf, 1, disk_sz, b->fp) != disk_sz) {
                done_dds++;
                continue;
            }
            const uint8_t *payload = raw_buf;
            size_t payload_len = disk_sz;
            if ((b->flags & 0x100u) && payload_len > 0) {
                uint8_t nlen = payload[0];
                if ((size_t)(1u + nlen) <= payload_len) {
                    payload += 1u + nlen;
                    payload_len -= 1u + nlen;
                }
            }
            const uint8_t *dds_data = payload;
            size_t dds_len = payload_len;
            if (is_comp) {
                if (payload_len < 4u) { done_dds++; continue; }
                uint32_t uncomp_sz = rd32(payload);
                if (uncomp_sz > 64u * 1024u * 1024u) { done_dds++; continue; }
                if (uncomp_sz > uncomp_cap) {
                    uint8_t *nb = realloc(uncomp_buf, uncomp_sz);
                    if (!nb) {
                        snprintf(bw.err, sizeof(bw.err), "Insufficient memory decompressing texture.");
                        ok = 0;
                        break;
                    }
                    uncomp_buf = nb;
                    uncomp_cap = uncomp_sz;
                }
                uLongf dst_len = (uLongf)uncomp_sz;
                if (uncompress(uncomp_buf, &dst_len, payload + 4, (uLong)(payload_len - 4)) != Z_OK) {
                    done_dds++;
                    continue;
                }
                dds_data = uncomp_buf;
                dds_len = (size_t)dst_len;
            }
            if (!process_dds_bytes(&bw, dds_data, dds_len)) {
                ok = 0;
                break;
            }
            done_dds++;
            if (progress_cb && ((done_dds & 15u) == 0u || done_dds == total_dds)) {
                const char *short_name = strrchr(r->name, '\\');
                if (!short_name) short_name = strrchr(r->name, '/');
                progress_cb(done_dds, total_dds, short_name ? short_name + 1 : r->name, ctx);
            }
        }
    }

    for (size_t li = 0; li < loose.count && ok; li++) {
        if (cancel_flag && __atomic_load_n(cancel_flag, __ATOMIC_RELAXED)) {
            snprintf(bw.err, sizeof(bw.err), "Cancelled.");
            ok = 0;
            break;
        }
        FILE *lf = fopen(loose.paths[li], "rb");
        if (lf) {
            struct stat st;
            if (fstat(fileno(lf), &st) == 0 && st.st_size > 128 && st.st_size <= 64LL * 1024 * 1024) {
                size_t lsz = (size_t)st.st_size;
                if (lsz > raw_cap) {
                    uint8_t *nb = realloc(raw_buf, lsz);
                    if (nb) { raw_buf = nb; raw_cap = lsz; }
                }
                if (lsz <= raw_cap && fread(raw_buf, 1, lsz, lf) == lsz) {
                    if (!process_dds_bytes(&bw, raw_buf, lsz)) ok = 0;
                }
            }
            fclose(lf);
        }
        done_dds++;
        if (progress_cb && ((done_dds & 15u) == 0u || done_dds == total_dds)) {
            const char *short_name = strrchr(loose.paths[li], '/');
            progress_cb(done_dds, total_dds, short_name ? short_name + 1 : loose.paths[li], ctx);
        }
    }

    if (cancel_flag && __atomic_load_n(cancel_flag, __ATOMIC_RELAXED)) {
        snprintf(bw.err, sizeof(bw.err), "Cancelled.");
        ok = 0;
    }
    if (ok) {
        uint64_t table_offset = bw.write_offset;
        size_t table_bytes = map.cap * sizeof(AstcCacheSlot);
        if (fwrite(map.slots, 1, table_bytes, out) != table_bytes) {
            snprintf(bw.err, sizeof(bw.err), "Failed writing ASTC index (%s).", strerror(errno));
            ok = 0;
        } else {
            memcpy(hdr.magic, ASTC_CACHE_MAGIC, 8);
            hdr.version = ASTC_CACHE_VERSION;
            hdr.fingerprint = fp;
            hdr.entry_count = (uint64_t)map.count;
            hdr.table_offset = table_offset;
            hdr.table_slots = (uint64_t)map.cap;
            if (fseeko(out, 0, SEEK_SET) != 0 || fwrite(&hdr, 1, sizeof(hdr), out) != sizeof(hdr) || fflush(out) != 0) {
                snprintf(bw.err, sizeof(bw.err), "Failed finalizing ASTC header (%s).", strerror(errno));
                ok = 0;
            }
        }
    }

    fclose(out);
    if (ok) {
        if (rename(tmp_path, cache_path) != 0) {
            snprintf(bw.err, sizeof(bw.err), "Could not save ASTC cache (%s).", strerror(errno));
            ok = 0;
        }
    }
    if (!ok) {
        unlink(tmp_path);
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "%s", bw.err[0] ? bw.err : "Texture optimization failed.");
    } else {
        fprintf(stderr, "[metal] built ASTC texture cache: %llu unique mips, %.1f MB\n",
                (unsigned long long)map.count, (double)(bw.write_offset + map.cap * sizeof(AstcCacheSlot)) / (1024.0 * 1024.0));
    }

    pthread_mutex_lock(&pool.mu);
    pool.shutdown = 1;
    pthread_cond_broadcast(&pool.cv_job);
    pthread_mutex_unlock(&pool.mu);
    for (int w = 0; w < worker_count; w++) pthread_join(workers[w], NULL);
    pthread_mutex_destroy(&pool.mu);
    pthread_cond_destroy(&pool.cv_job);
    pthread_cond_destroy(&pool.cv_done);

    free(raw_buf);
    free(uncomp_buf);
    free(bw.astc_buf);
    map_free(&map);
    for (size_t i = 0; i < n_bsas; i++) {
        if (open_bsas[i].fp) fclose(open_bsas[i].fp);
        for (size_t j = 0; j < open_bsas[i].count; j++) free(open_bsas[i].recs[j].name);
        free(open_bsas[i].recs);
    }
    free(open_bsas);
    for (size_t i = 0; i < loose.count; i++) free(loose.paths[i]);
    free(loose.paths);
    free_bsas(bsas, n_bsas);
    return ok;
}
