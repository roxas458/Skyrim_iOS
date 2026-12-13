#include "mod_vfs.h"
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>

typedef struct VFSFileEntry {
    char *key_lower;
    char *real_path;
    time_t virtual_mtime;
    struct VFSFileEntry *next;
} VFSFileEntry;

typedef struct VFSDirNode {
    char *key_lower;
    char *real_path;
    ModVFSDirEntry *entries;
    size_t count;
    size_t cap;
    struct VFSDirNode *next;
} VFSDirNode;

typedef struct VFSChildRef {
    char *composite_lower; // "<dir_lower>\x1f<child_lower>"
    VFSDirNode *dir;
    size_t index;
    struct VFSChildRef *next;
} VFSChildRef;

typedef struct {
    int active;
    char game_root[1024];
    char game_root_real[1024];
    char vanilla_data[1024];

    VFSFileEntry **file_buckets;
    size_t file_bucket_count;
    size_t file_count;

    VFSDirNode **dir_buckets;
    size_t dir_bucket_count;
    size_t dir_count;

    VFSChildRef **child_buckets;
    size_t child_bucket_count;
    size_t child_count;
} ModVFSState;

static ModVFSState g_vfs;

static uint64_t fnv1a_lower(const char *s) {
    uint64_t h = 14695981039346656037ULL;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        unsigned char c = (unsigned char)tolower(*p);
        h ^= c;
        h *= 1099511628211ULL;
    }
    return h;
}

static char *strdup_lower(const char *s) {
    size_t n = strlen(s);
    char *out = malloc(n + 1);
    if (!out) return NULL;
    for (size_t i = 0; i < n; i++) {
        out[i] = (char)tolower((unsigned char)s[i]);
    }
    out[n] = '\0';
    return out;
}

static void strip_trailing_slashes(char *p) {
    size_t n = strlen(p);
    while (n > 1 && p[n - 1] == '/') {
        p[--n] = '\0';
    }
}

void mod_vfs_reset(void) {
    if (g_vfs.file_buckets) {
        for (size_t i = 0; i < g_vfs.file_bucket_count; i++) {
            VFSFileEntry *e = g_vfs.file_buckets[i];
            while (e) {
                VFSFileEntry *nxt = e->next;
                free(e->key_lower);
                free(e->real_path);
                free(e);
                e = nxt;
            }
        }
        free(g_vfs.file_buckets);
    }
    if (g_vfs.dir_buckets) {
        for (size_t i = 0; i < g_vfs.dir_bucket_count; i++) {
            VFSDirNode *d = g_vfs.dir_buckets[i];
            while (d) {
                VFSDirNode *nxt = d->next;
                free(d->key_lower);
                free(d->real_path);
                for (size_t j = 0; j < d->count; j++) {
                    free((void *)d->entries[j].name);
                    free((void *)d->entries[j].real_path);
                }
                free(d->entries);
                free(d);
                d = nxt;
            }
        }
        free(g_vfs.dir_buckets);
    }
    if (g_vfs.child_buckets) {
        for (size_t i = 0; i < g_vfs.child_bucket_count; i++) {
            VFSChildRef *c = g_vfs.child_buckets[i];
            while (c) {
                VFSChildRef *nxt = c->next;
                free(c->composite_lower);
                free(c);
                c = nxt;
            }
        }
        free(g_vfs.child_buckets);
    }
    memset(&g_vfs, 0, sizeof(g_vfs));
}

int mod_vfs_is_active(void) {
    return g_vfs.active;
}

static void file_map_rehash(size_t new_cap) {
    VFSFileEntry **nb = calloc(new_cap, sizeof(*nb));
    if (!nb) return;
    for (size_t i = 0; i < g_vfs.file_bucket_count; i++) {
        VFSFileEntry *e = g_vfs.file_buckets[i];
        while (e) {
            VFSFileEntry *nxt = e->next;
            size_t b = (size_t)(fnv1a_lower(e->key_lower) % new_cap);
            e->next = nb[b];
            nb[b] = e;
            e = nxt;
        }
    }
    free(g_vfs.file_buckets);
    g_vfs.file_buckets = nb;
    g_vfs.file_bucket_count = new_cap;
}

static VFSFileEntry *file_map_find(const char *rel_lower) {
    if (!g_vfs.file_bucket_count) return NULL;
    size_t b = (size_t)(fnv1a_lower(rel_lower) % g_vfs.file_bucket_count);
    for (VFSFileEntry *e = g_vfs.file_buckets[b]; e; e = e->next) {
        if (strcmp(e->key_lower, rel_lower) == 0) return e;
    }
    return NULL;
}

static int file_map_put(const char *rel_path, const char *real_path) {
    char *kl = strdup_lower(rel_path);
    if (!kl) return 0;
    VFSFileEntry *existing = file_map_find(kl);
    if (existing) {
        free(kl);
        char *copy = strdup(real_path);
        if (copy) {
            free(existing->real_path);
            existing->real_path = copy;
        }
        return copy != NULL;
    }
    if (g_vfs.file_count + 1 > (g_vfs.file_bucket_count * 3) / 4) {
        file_map_rehash(g_vfs.file_bucket_count ? g_vfs.file_bucket_count * 2 : 1024);
    }
    size_t b = (size_t)(fnv1a_lower(kl) % g_vfs.file_bucket_count);
    VFSFileEntry *e = calloc(1, sizeof(*e));
    if (!e) { free(kl); return 0; }
    e->key_lower = kl;
    e->real_path = strdup(real_path);
    if (!e->real_path) { free(kl); free(e); return 0; }
    e->next = g_vfs.file_buckets[b];
    g_vfs.file_buckets[b] = e;
    g_vfs.file_count++;
    return 1;
}

static void dir_map_rehash(size_t new_cap) {
    VFSDirNode **nb = calloc(new_cap, sizeof(*nb));
    if (!nb) return;
    for (size_t i = 0; i < g_vfs.dir_bucket_count; i++) {
        VFSDirNode *d = g_vfs.dir_buckets[i];
        while (d) {
            VFSDirNode *nxt = d->next;
            size_t b = (size_t)(fnv1a_lower(d->key_lower) % new_cap);
            d->next = nb[b];
            nb[b] = d;
            d = nxt;
        }
    }
    free(g_vfs.dir_buckets);
    g_vfs.dir_buckets = nb;
    g_vfs.dir_bucket_count = new_cap;
}

static VFSDirNode *dir_map_find(const char *dir_lower) {
    if (!g_vfs.dir_bucket_count) return NULL;
    size_t b = (size_t)(fnv1a_lower(dir_lower) % g_vfs.dir_bucket_count);
    for (VFSDirNode *d = g_vfs.dir_buckets[b]; d; d = d->next) {
        if (strcmp(d->key_lower, dir_lower) == 0) return d;
    }
    return NULL;
}

static VFSDirNode *dir_map_get_or_create(const char *rel_dir, const char *real_path) {
    char *kl = strdup_lower(rel_dir);
    if (!kl) return NULL;
    VFSDirNode *d = dir_map_find(kl);
    if (d) {
        free(kl);
        if (real_path && real_path[0]) {
            char *copy = strdup(real_path);
            if (!copy) return NULL;
            free(d->real_path);
            d->real_path = copy;
        }
        return d;
    }
    if (g_vfs.dir_count + 1 > (g_vfs.dir_bucket_count * 3) / 4) {
        dir_map_rehash(g_vfs.dir_bucket_count ? g_vfs.dir_bucket_count * 2 : 256);
    }
    size_t b = (size_t)(fnv1a_lower(kl) % g_vfs.dir_bucket_count);
    d = calloc(1, sizeof(*d));
    if (!d) { free(kl); return NULL; }
    d->key_lower = kl;
    d->real_path = strdup(real_path ? real_path : "");
    if (!d->real_path) { free(kl); free(d); return NULL; }
    d->next = g_vfs.dir_buckets[b];
    g_vfs.dir_buckets[b] = d;
    g_vfs.dir_count++;
    return d;
}

static void child_map_rehash(size_t new_cap) {
    VFSChildRef **nb = calloc(new_cap, sizeof(*nb));
    if (!nb) return;
    for (size_t i = 0; i < g_vfs.child_bucket_count; i++) {
        VFSChildRef *c = g_vfs.child_buckets[i];
        while (c) {
            VFSChildRef *nxt = c->next;
            size_t b = (size_t)(fnv1a_lower(c->composite_lower) % new_cap);
            c->next = nb[b];
            nb[b] = c;
            c = nxt;
        }
    }
    free(g_vfs.child_buckets);
    g_vfs.child_buckets = nb;
    g_vfs.child_bucket_count = new_cap;
}

static VFSChildRef *child_map_find(const char *composite_lower) {
    if (!g_vfs.child_bucket_count) return NULL;
    size_t b = (size_t)(fnv1a_lower(composite_lower) % g_vfs.child_bucket_count);
    for (VFSChildRef *c = g_vfs.child_buckets[b]; c; c = c->next) {
        if (strcmp(c->composite_lower, composite_lower) == 0) return c;
    }
    return NULL;
}

static int dir_add_or_update_child(VFSDirNode *parent, const char *name, const char *real_path, int is_dir) {
    if (!parent || !name || !name[0]) return 0;
    size_t dl = strlen(parent->key_lower);
    size_t nl = strlen(name);
    char *comp = malloc(dl + 1 + nl + 1);
    if (!comp) return 0;
    memcpy(comp, parent->key_lower, dl);
    comp[dl] = '\x1f';
    for (size_t i = 0; i < nl; i++) comp[dl + 1 + i] = (char)tolower((unsigned char)name[i]);
    comp[dl + 1 + nl] = '\0';

    VFSChildRef *ref = child_map_find(comp);
    if (ref) {
        free(comp);
        ModVFSDirEntry *entry = &ref->dir->entries[ref->index];
        char *ncopy = strdup(name);
        char *rcopy = strdup(real_path);
        if (ncopy) { free((void *)entry->name); entry->name = ncopy; }
        if (rcopy) { free((void *)entry->real_path); entry->real_path = rcopy; }
        // A file and a directory cannot share the same virtual name.
        return ncopy && rcopy && entry->is_dir == is_dir;
    }

    if (parent->count >= parent->cap) {
        size_t ncap = parent->cap ? parent->cap * 2 : 16;
        ModVFSDirEntry *na = realloc(parent->entries, ncap * sizeof(*na));
        if (!na) { free(comp); return 0; }
        parent->entries = na;
        parent->cap = ncap;
    }
    size_t idx = parent->count++;
    parent->entries[idx].name = strdup(name);
    parent->entries[idx].real_path = strdup(real_path);
    if (!parent->entries[idx].name || !parent->entries[idx].real_path) {
        free(comp);
        return 0;
    }
    parent->entries[idx].is_dir = is_dir;
    parent->entries[idx].virtual_mtime = 0;

    if (g_vfs.child_count + 1 > (g_vfs.child_bucket_count * 3) / 4) {
        child_map_rehash(g_vfs.child_bucket_count ? g_vfs.child_bucket_count * 2 : 2048);
    }
    size_t b = (size_t)(fnv1a_lower(comp) % g_vfs.child_bucket_count);
    VFSChildRef *c = calloc(1, sizeof(*c));
    if (!c) { free(comp); return 0; }
    c->composite_lower = comp;
    c->dir = parent;
    c->index = idx;
    c->next = g_vfs.child_buckets[b];
    g_vfs.child_buckets[b] = c;
    g_vfs.child_count++;
    return 1;
}

static int should_skip_dirent(const char *name, int top_level_mod) {
    if (!name || !name[0]) return 1;
    if (name[0] == '.') {
        if (name[1] == '\0') return 1;
        if (name[1] == '.' && name[2] == '\0') return 1;
        if (name[1] == '_') return 1;
        if (strcasecmp(name, ".DS_Store") == 0) return 1;
    }
    if (top_level_mod && strcasecmp(name, "fomod") == 0) return 1;
    return 0;
}

// Indexing is single-threaded before guest launch. Reuse two path buffers
// through the walk so a deep directory cannot consume kilobytes per frame.
typedef struct {
    char host[1400];
    char rel[1024];
} ScanPaths;

static int scan_tree(ScanPaths *paths, VFSDirNode *parent_node, int is_mod_top) {
    DIR *d = opendir(paths->host);
    if (!d) return 0;
    size_t hl = strlen(paths->host), rl = strlen(paths->rel);
    int ok = 1;
    while (ok) {
        errno = 0;
        struct dirent *e = readdir(d);
        if (!e) {
            ok = errno == 0;
            break;
        }
        if (should_skip_dirent(e->d_name, is_mod_top)) continue;
        size_t nl = strlen(e->d_name);
        if (hl + nl + 2 > sizeof(paths->host) || rl + !!rl + nl + 1 > sizeof(paths->rel)) {
            ok = 0;
            break;
        }
        paths->host[hl] = '/';
        memcpy(paths->host + hl + 1, e->d_name, nl + 1);
        if (rl) paths->rel[rl] = '/';
        memcpy(paths->rel + rl + !!rl, e->d_name, nl + 1);

        struct stat st;
        if (lstat(paths->host, &st) != 0) {
            ok = 0;
        } else if (S_ISDIR(st.st_mode)) {
            VFSDirNode *sub = dir_map_get_or_create(paths->rel, paths->host);
            ok = sub && dir_add_or_update_child(parent_node, e->d_name, paths->host, 1)
                     && scan_tree(paths, sub, 0);
        } else if (S_ISREG(st.st_mode)) {
            ok = file_map_put(paths->rel, paths->host)
              && dir_add_or_update_child(parent_node, e->d_name, paths->host, 0);
        }
        // Never follow nested symlinks into another mod, the saves, or a cycle.
        paths->host[hl] = paths->rel[rl] = '\0';
    }
    closedir(d);
    return ok;
}

static int copy_path(char *dest, size_t capacity, const char *path) {
    size_t len = strlen(path);
    if (len >= capacity) return 0;
    memcpy(dest, path, len + 1);
    return 1;
}

int mod_vfs_configure(const char *game_root, const char *const *mod_dirs, size_t mod_count) {
    mod_vfs_reset();

    if (!game_root || !game_root[0]) return 0;
    if (!mod_count) return 1;
    if (!mod_dirs || !copy_path(g_vfs.game_root, sizeof(g_vfs.game_root), game_root)) return 0;
    strip_trailing_slashes(g_vfs.game_root);
    // realpath's caller-provided buffer must hold PATH_MAX, which may exceed
    // the VFS path limit. Let libc allocate it, then check before copying.
    char *canonical = realpath(g_vfs.game_root, NULL);
    if (!canonical) return 0;
    int fits = copy_path(g_vfs.game_root_real, sizeof(g_vfs.game_root_real), canonical);
    free(canonical);
    if (!fits) return 0;

    // Locate vanilla Data case-insensitively. A missing Data folder is valid
    // for a mods-only overlay, but do not mount an unreadable directory.
    size_t root_len = strlen(g_vfs.game_root);
    if (root_len + sizeof("/Data") > sizeof(g_vfs.vanilla_data)) return 0;
    memcpy(g_vfs.vanilla_data, g_vfs.game_root, root_len);
    memcpy(g_vfs.vanilla_data + root_len, "/Data", sizeof("/Data"));
    struct stat dst;
    if (stat(g_vfs.vanilla_data, &dst) != 0) {
        if (errno != ENOENT) return 0;
        DIR *rd = opendir(g_vfs.game_root);
        if (!rd) return 0;
        struct dirent *de;
        while ((de = readdir(rd))) {
            if (strcasecmp(de->d_name, "data") == 0) {
                memcpy(g_vfs.vanilla_data + root_len + 1, de->d_name, sizeof("Data"));
                break;
            }
        }
        closedir(rd);
    }
    int has_data = stat(g_vfs.vanilla_data, &dst) == 0;
    if (has_data ? !S_ISDIR(dst.st_mode) : errno != ENOENT) return 0;

    g_vfs.file_bucket_count = 4096;
    g_vfs.file_buckets = calloc(g_vfs.file_bucket_count, sizeof(*g_vfs.file_buckets));
    g_vfs.dir_bucket_count = 512;
    g_vfs.dir_buckets = calloc(g_vfs.dir_bucket_count, sizeof(*g_vfs.dir_buckets));
    g_vfs.child_bucket_count = 4096;
    g_vfs.child_buckets = calloc(g_vfs.child_bucket_count, sizeof(*g_vfs.child_buckets));
    if (!g_vfs.file_buckets || !g_vfs.dir_buckets || !g_vfs.child_buckets) {
        mod_vfs_reset();
        return 0;
    }

    VFSDirNode *root_node = dir_map_get_or_create("", g_vfs.vanilla_data);
    ScanPaths paths = {0};
    if (!root_node) goto failed;
    if (has_data) {
        if (!copy_path(paths.host, sizeof(paths.host), g_vfs.vanilla_data)
            || !scan_tree(&paths, root_node, 0)) goto failed;
    }
    for (size_t i = 0; i < mod_count; i++) {
        struct stat st;
        if (!mod_dirs[i] || !mod_dirs[i][0] ||
            !copy_path(paths.host, sizeof(paths.host), mod_dirs[i])) goto failed;
        strip_trailing_slashes(paths.host);
        if (lstat(paths.host, &st) != 0 || !S_ISDIR(st.st_mode) ||
            !scan_tree(&paths, root_node, 1)) goto failed;
    }

    g_vfs.active = 1;
    fprintf(stderr, "[vfs] active: %zu mod(s), %zu virtual files, %zu directories\n",
            mod_count, g_vfs.file_count, g_vfs.dir_count);
    return 1;

failed:
    // Never expose a partial overlay as a successful mount.
    mod_vfs_reset();
    return 0;
}

// Same bound as ScanPaths.rel. Lookups run for every guest file operation.
static int lookup_key(const char *rel, char *out, size_t cap) {
    size_t i = 0;
    for (; rel[i]; ++i) {
        if (i + 1 >= cap) return 0;
        out[i] = rel[i] == '\\' ? '/' : (char)tolower((unsigned char)rel[i]);
    }
    out[i] = '\0';
    strip_trailing_slashes(out);
    if (strcmp(out, "/") == 0) out[0] = '\0';
    return 1;
}

void mod_vfs_set_plugin_order(const char *const *plugin_names, size_t plugin_count) {
    if (!g_vfs.active || (plugin_count && !plugin_names)) return;
    char comp[1025] = { '\x1f' };
    VFSDirNode *root = dir_map_find("");
    for (size_t i = 0; root && i < root->count; i++) {
        ModVFSDirEntry *entry = &root->entries[i];
        if (!entry->virtual_mtime) continue;
        entry->virtual_mtime = 0;
        if (!lookup_key(entry->name, comp + 1, sizeof(comp) - 1)) continue;
        VFSFileEntry *file = file_map_find(comp + 1);
        if (file) file->virtual_mtime = 0;
    }
    const time_t base_mtime = 1700000000;
    for (size_t i = 0; i < plugin_count; i++) {
        const char *name = plugin_names[i];
        if (!name || !name[0] || !lookup_key(name, comp + 1, sizeof(comp) - 1)) continue;
        VFSChildRef *child = child_map_find(comp);
        VFSFileEntry *file = file_map_find(comp + 1);
        if (file && child && child->dir == root) {
            time_t mt = base_mtime + (time_t)(i * 60);
            file->virtual_mtime = mt;
            root->entries[child->index].virtual_mtime = mt;
        }
    }
}

static int match_root_prefix(const char *norm, const char *root, const char **after_root) {
    size_t rlen = strlen(root);
    if (!rlen || strncmp(norm, root, rlen) != 0) return 0;
    if (norm[rlen] != '/') return 0;
    *after_root = norm + rlen + 1;
    return 1;
}

int mod_vfs_extract_data_rel(const char *path, char *rel_out, size_t rel_cap) {
    if (!g_vfs.active || !path || !rel_out || rel_cap == 0) return 0;
    char norm[1024];
    size_t k = 0;
    for (const char *p = path; *p; p++) {
        char c = (*p == '\\') ? '/' : *p;
        if (c == '/' && k > 0 && norm[k - 1] == '/') continue;
        if (k + 1 >= sizeof(norm)) return 0;
        norm[k++] = c;
    }
    norm[k] = '\0';
    strip_trailing_slashes(norm);

    const char *scan = norm;
    if (strncmp(scan, "./", 2) == 0) scan += 2;

    const char *after_root = NULL;
    if (match_root_prefix(scan, g_vfs.game_root, &after_root)) {
        scan = after_root;
    } else if (match_root_prefix(scan, g_vfs.game_root_real, &after_root)) {
        scan = after_root;
    }

    if (strncasecmp(scan, "data", 4) != 0) return 0;
    if (scan[4] == '\0') {
        rel_out[0] = '\0';
        return 1;
    }
    if (scan[4] != '/') return 0;

    const char *rel = scan + 5;
    while (*rel == '/') rel++;
    return copy_path(rel_out, rel_cap, rel);
}

int mod_vfs_resolve(const char *rel_path, char *out_path, size_t out_cap, time_t *out_virtual_mtime) {
    if (!g_vfs.active || !rel_path || !out_path || out_cap == 0) return 0;
    char key[1024];
    if (!lookup_key(rel_path, key, sizeof(key))) return 0;
    VFSFileEntry *fe = file_map_find(key);
    if (fe) {
        if (!copy_path(out_path, out_cap, fe->real_path)) return 0;
        if (out_virtual_mtime) *out_virtual_mtime = fe->virtual_mtime;
        return 1;
    }

    VFSDirNode *dn = dir_map_find(key);
    if (!dn || !dn->real_path[0] || !copy_path(out_path, out_cap, dn->real_path)) return 0;
    if (out_virtual_mtime) *out_virtual_mtime = 0;
    return 1;
}

const ModVFSDirEntry *mod_vfs_dir_entries(const char *rel_dir, size_t *out_count) {
    if (out_count) *out_count = 0;
    if (!g_vfs.active || !rel_dir) return NULL;
    char key[1024];
    if (!lookup_key(rel_dir, key, sizeof(key))) return NULL;
    VFSDirNode *dn = dir_map_find(key);
    if (!dn) return NULL;
    if (out_count) *out_count = dn->count;
    return dn->entries;
}
