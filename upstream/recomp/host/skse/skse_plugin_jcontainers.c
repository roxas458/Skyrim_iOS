#include "skse_plugins.h"
#include "skse_papyrus.h"
#include "skse_papyrus_internal.h"
#include "skse_cosave.h"
#include "skse_json.h"
#include "mod_vfs.h"
#include <ctype.h>
#include <dirent.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>

#define JC_API_VERSION     3
#define JC_FEATURE_VERSION 3

typedef enum {
    JC_VT_NONE   = 0,
    JC_VT_INT    = 2,
    JC_VT_FLOAT  = 3,
    JC_VT_FORM   = 4,
    JC_VT_OBJ    = 5,
    JC_VT_STRING = 6,
} JCValType;

typedef enum {
    JC_KIND_FREE = 0,
    JC_KIND_ARRAY,
    JC_KIND_MAP,
    JC_KIND_INTMAP,
    JC_KIND_FORMMAP,
} JCKind;

typedef struct {
    JCValType   type;
    int32_t     i;
    float       f;
    SKSEFormRef form;
    int32_t     obj;
    char       *s;
} JCVal;

typedef struct { char *key; JCVal val; }       JCMapEntry;
typedef struct { int32_t key; JCVal val; }     JCIntMapEntry;
typedef struct { SKSEFormRef key; JCVal val; } JCFormMapEntry;

typedef struct {
    JCKind   kind;
    int32_t  id;
    int32_t  refcount;
    uint8_t  ever_retained;
    uint8_t  pinned;
    char    *tag;
    char    *pool;
    union {
        struct { JCVal          *items; size_t len, cap; } arr;
        struct { JCMapEntry     *items; size_t len, cap; } map;
        struct { JCIntMapEntry  *items; size_t len, cap; } imap;
        struct { JCFormMapEntry *items; size_t len, cap; } fmap;
    } u;
} JCObj;

static pthread_mutex_t g_jc_lock = PTHREAD_MUTEX_INITIALIZER;
static JCObj  *g_jc_objs;      // 1-based handle ids stored at index (id - 1)
static size_t  g_jc_cap;
static int32_t g_jc_jdb_root = 0;

static char *jc_strdup(const char *s) {
    if (!s) s = "";
    size_t n = strlen(s);
    char *p = (char *)malloc(n + 1u);
    if (p) memcpy(p, s, n + 1u);
    return p;
}

static JCObj *jc_get_obj(int32_t id) {
    if (id <= 0 || (size_t)id > g_jc_cap) return NULL;
    JCObj *o = &g_jc_objs[id - 1];
    return (o->kind != JC_KIND_FREE) ? o : NULL;
}

static void jc_decref_child_locked(int32_t id);

static void jc_val_clear_locked(JCVal *v) {
    if (!v) return;
    if (v->type == JC_VT_STRING) {
        free(v->s);
    } else if (v->type == JC_VT_OBJ && v->obj > 0) {
        int32_t child = v->obj;
        v->obj = 0;
        v->type = JC_VT_NONE;
        jc_decref_child_locked(child);
        return;
    }
    memset(v, 0, sizeof(*v));
}

static JCVal jc_val_copy_locked(const JCVal *src) {
    JCVal dst;
    memset(&dst, 0, sizeof(dst));
    if (!src) return dst;
    dst = *src;
    if (src->type == JC_VT_STRING) {
        dst.s = jc_strdup(src->s);
    } else if (src->type == JC_VT_OBJ && src->obj > 0) {
        JCObj *ch = jc_get_obj(src->obj);
        if (ch) { ch->refcount++; ch->ever_retained = 1u; }
        else dst.type = JC_VT_NONE, dst.obj = 0;
    }
    return dst;
}

static void jc_obj_clear_contents_locked(JCObj *o) {
    if (!o) return;
    switch (o->kind) {
    case JC_KIND_ARRAY:
        for (size_t i = 0u; i < o->u.arr.len; i++) jc_val_clear_locked(&o->u.arr.items[i]);
        o->u.arr.len = 0u;
        break;
    case JC_KIND_MAP:
        for (size_t i = 0u; i < o->u.map.len; i++) {
            free(o->u.map.items[i].key);
            jc_val_clear_locked(&o->u.map.items[i].val);
        }
        o->u.map.len = 0u;
        break;
    case JC_KIND_INTMAP:
        for (size_t i = 0u; i < o->u.imap.len; i++) jc_val_clear_locked(&o->u.imap.items[i].val);
        o->u.imap.len = 0u;
        break;
    case JC_KIND_FORMMAP:
        for (size_t i = 0u; i < o->u.fmap.len; i++) jc_val_clear_locked(&o->u.fmap.items[i].val);
        o->u.fmap.len = 0u;
        break;
    default:
        break;
    }
}

static void jc_obj_destroy_locked(JCObj *o) {
    if (!o || o->kind == JC_KIND_FREE || o->pinned) return;
    JCKind k = o->kind;
    o->kind = JC_KIND_FREE; // guard against re-entrant cycles first
    switch (k) {
    case JC_KIND_ARRAY:
        for (size_t i = 0u; i < o->u.arr.len; i++) jc_val_clear_locked(&o->u.arr.items[i]);
        free(o->u.arr.items);
        break;
    case JC_KIND_MAP:
        for (size_t i = 0u; i < o->u.map.len; i++) {
            free(o->u.map.items[i].key);
            jc_val_clear_locked(&o->u.map.items[i].val);
        }
        free(o->u.map.items);
        break;
    case JC_KIND_INTMAP:
        for (size_t i = 0u; i < o->u.imap.len; i++) jc_val_clear_locked(&o->u.imap.items[i].val);
        free(o->u.imap.items);
        break;
    case JC_KIND_FORMMAP:
        for (size_t i = 0u; i < o->u.fmap.len; i++) jc_val_clear_locked(&o->u.fmap.items[i].val);
        free(o->u.fmap.items);
        break;
    default:
        break;
    }
    free(o->tag);
    free(o->pool);
    memset(o, 0, sizeof(*o));
}

static void jc_decref_child_locked(int32_t id) {
    JCObj *o = jc_get_obj(id);
    if (!o || o->pinned) return;
    if (o->refcount > 0) o->refcount--;
    if (o->refcount <= 0 && o->ever_retained) {
        jc_obj_destroy_locked(o);
    }
}

static int32_t jc_alloc_locked(JCKind kind, int32_t preferred_id) {
    if (preferred_id > 0) {
        if ((size_t)preferred_id > g_jc_cap) {
            size_t ncap = (size_t)preferred_id + 32u;
            JCObj *np = (JCObj *)realloc(g_jc_objs, ncap * sizeof(JCObj));
            if (!np) return 0;
            memset(np + g_jc_cap, 0, (ncap - g_jc_cap) * sizeof(JCObj));
            g_jc_objs = np;
            g_jc_cap = ncap;
        }
        JCObj *o = &g_jc_objs[preferred_id - 1];
        if (o->kind == JC_KIND_FREE) {
            memset(o, 0, sizeof(*o));
            o->kind = kind;
            o->id = preferred_id;
            return preferred_id;
        }
    }
    for (size_t i = 0u; i < g_jc_cap; i++) {
        if (g_jc_objs[i].kind == JC_KIND_FREE) {
            memset(&g_jc_objs[i], 0, sizeof(JCObj));
            g_jc_objs[i].kind = kind;
            g_jc_objs[i].id = (int32_t)(i + 1u);
            return g_jc_objs[i].id;
        }
    }
    size_t ncap = g_jc_cap ? g_jc_cap * 2u : 64u;
    JCObj *np = (JCObj *)realloc(g_jc_objs, ncap * sizeof(JCObj));
    if (!np) return 0;
    memset(np + g_jc_cap, 0, (ncap - g_jc_cap) * sizeof(JCObj));
    size_t slot = g_jc_cap;
    g_jc_objs = np;
    g_jc_cap = ncap;
    g_jc_objs[slot].kind = kind;
    g_jc_objs[slot].id = (int32_t)(slot + 1u);
    return g_jc_objs[slot].id;
}

static int32_t jc_ensure_jdb_locked(void) {
    JCObj *r = jc_get_obj(g_jc_jdb_root);
    if (r && r->kind == JC_KIND_MAP) return g_jc_jdb_root;
    int32_t id = jc_alloc_locked(JC_KIND_MAP, 0);
    if (id > 0) {
        JCObj *o = jc_get_obj(id);
        o->refcount = 1;
        o->ever_retained = 1u;
        o->pinned = 1u;
        g_jc_jdb_root = id;
    }
    return g_jc_jdb_root;
}

void skse_plugin_jcontainers_reset(void) {
    pthread_mutex_lock(&g_jc_lock);
    for (size_t i = 0u; i < g_jc_cap; i++) {
        g_jc_objs[i].pinned = 0u;
        if (g_jc_objs[i].kind != JC_KIND_FREE) jc_obj_destroy_locked(&g_jc_objs[i]);
    }
    free(g_jc_objs);
    g_jc_objs = NULL;
    g_jc_cap = 0u;
    g_jc_jdb_root = 0;
    pthread_mutex_unlock(&g_jc_lock);
}

// ---- Low-level Container Operations (locked) ----------------------------------------------------

static int jc_arr_push_locked(JCObj *a, const JCVal *val, int32_t at_idx) {
    if (!a || a->kind != JC_KIND_ARRAY) return 0;
    size_t pos = a->u.arr.len;
    if (at_idx >= 0) {
        if ((size_t)at_idx > a->u.arr.len) return 0;
        pos = (size_t)at_idx;
    }
    if (a->u.arr.len == a->u.arr.cap) {
        size_t ncap = a->u.arr.cap ? a->u.arr.cap * 2u : 8u;
        JCVal *ni = (JCVal *)realloc(a->u.arr.items, ncap * sizeof(JCVal));
        if (!ni) return 0;
        a->u.arr.items = ni;
        a->u.arr.cap = ncap;
    }
    if (pos < a->u.arr.len) {
        memmove(&a->u.arr.items[pos + 1u], &a->u.arr.items[pos],
                (a->u.arr.len - pos) * sizeof(JCVal));
    }
    a->u.arr.items[pos] = jc_val_copy_locked(val);
    a->u.arr.len++;
    return 1;
}

static int jc_arr_set_locked(JCObj *a, int32_t idx, const JCVal *val) {
    if (!a || a->kind != JC_KIND_ARRAY) return 0;
    int32_t len = (int32_t)a->u.arr.len;
    if (idx < 0) idx += len;
    if (idx < 0 || idx >= len) return 0;
    JCVal copy = jc_val_copy_locked(val); // copy first in case val aliases inside a
    jc_val_clear_locked(&a->u.arr.items[idx]);
    a->u.arr.items[idx] = copy;
    return 1;
}

static const JCVal *jc_arr_get_locked(const JCObj *a, int32_t idx) {
    if (!a || a->kind != JC_KIND_ARRAY) return NULL;
    int32_t len = (int32_t)a->u.arr.len;
    if (idx < 0) idx += len;
    if (idx < 0 || idx >= len) return NULL;
    return &a->u.arr.items[idx];
}

static size_t jc_map_find_locked(const JCObj *m, const char *key) {
    if (!m || m->kind != JC_KIND_MAP || !key) return (size_t)-1;
    for (size_t i = 0u; i < m->u.map.len; i++) {
        if (strcasecmp(m->u.map.items[i].key, key) == 0) return i;
    }
    return (size_t)-1;
}

static int jc_map_set_locked(JCObj *m, const char *key, const JCVal *val) {
    if (!m || m->kind != JC_KIND_MAP || !key) return 0;
    JCVal copy = jc_val_copy_locked(val);
    size_t idx = jc_map_find_locked(m, key);
    if (idx != (size_t)-1) {
        jc_val_clear_locked(&m->u.map.items[idx].val);
        m->u.map.items[idx].val = copy;
        return 1;
    }
    if (m->u.map.len == m->u.map.cap) {
        size_t ncap = m->u.map.cap ? m->u.map.cap * 2u : 8u;
        JCMapEntry *ni = (JCMapEntry *)realloc(m->u.map.items, ncap * sizeof(JCMapEntry));
        if (!ni) { jc_val_clear_locked(&copy); return 0; }
        m->u.map.items = ni;
        m->u.map.cap = ncap;
    }
    m->u.map.items[m->u.map.len].key = jc_strdup(key);
    m->u.map.items[m->u.map.len].val = copy;
    m->u.map.len++;
    return 1;
}

static size_t jc_imap_find_locked(const JCObj *m, int32_t key) {
    if (!m || m->kind != JC_KIND_INTMAP) return (size_t)-1;
    for (size_t i = 0u; i < m->u.imap.len; i++) {
        if (m->u.imap.items[i].key == key) return i;
    }
    return (size_t)-1;
}

static int jc_imap_set_locked(JCObj *m, int32_t key, const JCVal *val) {
    if (!m || m->kind != JC_KIND_INTMAP) return 0;
    JCVal copy = jc_val_copy_locked(val);
    size_t idx = jc_imap_find_locked(m, key);
    if (idx != (size_t)-1) {
        jc_val_clear_locked(&m->u.imap.items[idx].val);
        m->u.imap.items[idx].val = copy;
        return 1;
    }
    if (m->u.imap.len == m->u.imap.cap) {
        size_t ncap = m->u.imap.cap ? m->u.imap.cap * 2u : 8u;
        JCIntMapEntry *ni = (JCIntMapEntry *)realloc(m->u.imap.items, ncap * sizeof(JCIntMapEntry));
        if (!ni) { jc_val_clear_locked(&copy); return 0; }
        m->u.imap.items = ni;
        m->u.imap.cap = ncap;
    }
    m->u.imap.items[m->u.imap.len].key = key;
    m->u.imap.items[m->u.imap.len].val = copy;
    m->u.imap.len++;
    return 1;
}

static size_t jc_fmap_find_locked(const JCObj *m, const SKSEFormRef *key) {
    if (!m || m->kind != JC_KIND_FORMMAP || !key) return (size_t)-1;
    for (size_t i = 0u; i < m->u.fmap.len; i++) {
        if (skse_formref_equal(&m->u.fmap.items[i].key, key)) return i;
    }
    return (size_t)-1;
}

static int jc_fmap_set_locked(JCObj *m, const SKSEFormRef *key, const JCVal *val) {
    if (!m || m->kind != JC_KIND_FORMMAP || !key) return 0;
    JCVal copy = jc_val_copy_locked(val);
    size_t idx = jc_fmap_find_locked(m, key);
    if (idx != (size_t)-1) {
        jc_val_clear_locked(&m->u.fmap.items[idx].val);
        m->u.fmap.items[idx].val = copy;
        return 1;
    }
    if (m->u.fmap.len == m->u.fmap.cap) {
        size_t ncap = m->u.fmap.cap ? m->u.fmap.cap * 2u : 8u;
        JCFormMapEntry *ni = (JCFormMapEntry *)realloc(m->u.fmap.items, ncap * sizeof(JCFormMapEntry));
        if (!ni) { jc_val_clear_locked(&copy); return 0; }
        m->u.fmap.items = ni;
        m->u.fmap.cap = ncap;
    }
    m->u.fmap.items[m->u.fmap.len].key = *key;
    m->u.fmap.items[m->u.fmap.len].val = copy;
    m->u.fmap.len++;
    return 1;
}

// ---- Value Conversions & Snapshot Return --------------------------------------------------------

static JCVal jc_ctx_arg_val(PapyrusCtx *ctx, JCValType t, int idx) {
    JCVal v;
    memset(&v, 0, sizeof(v));
    v.type = t;
    if (t == JC_VT_INT)         v.i = skse_ctx_int(ctx, idx, 0);
    else if (t == JC_VT_FLOAT)  v.f = skse_ctx_float(ctx, idx, 0.0f);
    else if (t == JC_VT_STRING) v.s = (char *)skse_ctx_str(ctx, idx);
    else if (t == JC_VT_OBJ)    v.obj = skse_ctx_int(ctx, idx, 0);
    else if (t == JC_VT_FORM)   v.form = skse_formref_from_ptr(skse_ctx_form(ctx, idx));
    return v;
}

static void jc_ret_val_unlocked(PapyrusCtx *ctx, JCValType want, const JCVal *snap, int has_val, int def_idx) {
    if (!has_val || !snap || snap->type == JC_VT_NONE) {
        if (want == JC_VT_INT)         skse_ctx_ret_int(ctx, def_idx >= 0 ? skse_ctx_int(ctx, def_idx, 0) : 0);
        else if (want == JC_VT_FLOAT)  skse_ctx_ret_float(ctx, def_idx >= 0 ? skse_ctx_float(ctx, def_idx, 0.0f) : 0.0f);
        else if (want == JC_VT_STRING) skse_ctx_ret_str(ctx, def_idx >= 0 ? skse_ctx_str(ctx, def_idx) : "");
        else if (want == JC_VT_OBJ)    skse_ctx_ret_int(ctx, def_idx >= 0 ? skse_ctx_int(ctx, def_idx, 0) : 0);
        else                           skse_ctx_ret_form(ctx, def_idx >= 0 ? skse_ctx_form(ctx, def_idx) : 0u);
        return;
    }
    switch (want) {
    case JC_VT_INT:
        if (snap->type == JC_VT_INT)        skse_ctx_ret_int(ctx, snap->i);
        else if (snap->type == JC_VT_FLOAT) skse_ctx_ret_int(ctx, (int32_t)snap->f);
        else skse_ctx_ret_int(ctx, def_idx >= 0 ? skse_ctx_int(ctx, def_idx, 0) : 0);
        break;
    case JC_VT_FLOAT:
        if (snap->type == JC_VT_FLOAT)    skse_ctx_ret_float(ctx, snap->f);
        else if (snap->type == JC_VT_INT) skse_ctx_ret_float(ctx, (float)snap->i);
        else skse_ctx_ret_float(ctx, def_idx >= 0 ? skse_ctx_float(ctx, def_idx, 0.0f) : 0.0f);
        break;
    case JC_VT_STRING:
        if (snap->type == JC_VT_STRING) skse_ctx_ret_str(ctx, snap->s ? snap->s : "");
        else skse_ctx_ret_str(ctx, def_idx >= 0 ? skse_ctx_str(ctx, def_idx) : "");
        break;
    case JC_VT_OBJ:
        if (snap->type == JC_VT_OBJ) skse_ctx_ret_int(ctx, snap->obj);
        else skse_ctx_ret_int(ctx, def_idx >= 0 ? skse_ctx_int(ctx, def_idx, 0) : 0);
        break;
    case JC_VT_FORM:
        if (snap->type == JC_VT_FORM) skse_ctx_ret_form(ctx, skse_formref_resolve_ptr(ctx->c, &snap->form));
        else skse_ctx_ret_form(ctx, def_idx >= 0 ? skse_ctx_form(ctx, def_idx) : 0u);
        break;
    default:
        break;
    }
}

static JCVal jc_snap_val_locked(const JCVal *v) {
    JCVal snap;
    memset(&snap, 0, sizeof(snap));
    if (!v) return snap;
    snap = *v;
    if (v->type == JC_VT_STRING) snap.s = jc_strdup(v->s);
    return snap;
}
static void jc_free_snap(JCVal *snap) {
    if (snap && snap->type == JC_VT_STRING) free(snap->s);
    if (snap) memset(snap, 0, sizeof(*snap));
}

// ---- Path Solver (.a.b[0], @maxNum, @minNum, @sum, @count, @keys, @values) ------------------------

typedef struct {
    int  is_idx;
    int  is_op;
    char key[128];
    int  idx;
} JCPathSeg;

static int jc_parse_path(const char *path, JCPathSeg *segs, int max_segs) {
    if (!path) return 0;
    const char *p = path;
    while (*p == '.') p++;
    int n = 0;
    while (*p && n < max_segs) {
        if (*p == '[') {
            p++;
            char *endp = NULL;
            long idx = strtol(p, &endp, 10);
            if (!endp || *endp != ']') return -1;
            segs[n].is_idx = 1;
            segs[n].is_op = 0;
            segs[n].key[0] = '\0';
            segs[n].idx = (int)idx;
            n++;
            p = endp + 1;
            while (*p == '.') p++;
        } else {
            const char *start = p;
            if (*p == '@') p++;
            while (*p && *p != '.' && *p != '[' && *p != '@') p++;
            size_t len = (size_t)(p - start);
            if (len == 0u || len >= sizeof(segs[n].key)) return -1;
            segs[n].is_idx = 0;
            segs[n].is_op = (start[0] == '@');
            memcpy(segs[n].key, start, len);
            segs[n].key[len] = '\0';
            segs[n].idx = 0;
            n++;
            while (*p == '.') p++;
        }
    }
    return n;
}

static size_t jc_obj_len_locked(const JCObj *o) {
    if (!o) return 0u;
    switch (o->kind) {
    case JC_KIND_ARRAY:   return o->u.arr.len;
    case JC_KIND_MAP:     return o->u.map.len;
    case JC_KIND_INTMAP:  return o->u.imap.len;
    case JC_KIND_FORMMAP: return o->u.fmap.len;
    default:              return 0u;
    }
}

static const JCVal *jc_obj_nth_val_locked(const JCObj *o, size_t i) {
    switch (o->kind) {
    case JC_KIND_ARRAY:   return i < o->u.arr.len ? &o->u.arr.items[i] : NULL;
    case JC_KIND_MAP:     return i < o->u.map.len ? &o->u.map.items[i].val : NULL;
    case JC_KIND_INTMAP:  return i < o->u.imap.len ? &o->u.imap.items[i].val : NULL;
    case JC_KIND_FORMMAP: return i < o->u.fmap.len ? &o->u.fmap.items[i].val : NULL;
    default:              return NULL;
    }
}

static int jc_solve_eval_op_locked(JCObj *o, const char *op, JCVal *out_snap, int *out_temp_obj) {
    *out_temp_obj = 0;
    if (!o) return 0;
    if (strcasecmp(op, "@count") == 0) {
        out_snap->type = JC_VT_INT;
        out_snap->i = (int32_t)jc_obj_len_locked(o);
        return 1;
    }
    if (strcasecmp(op, "@keys") == 0) {
        int32_t aid = jc_alloc_locked(JC_KIND_ARRAY, 0);
        JCObj *a = jc_get_obj(aid);
        if (!a) return 0;
        if (o->kind == JC_KIND_MAP) {
            for (size_t i = 0u; i < o->u.map.len; i++) {
                JCVal kv = { .type = JC_VT_STRING, .s = o->u.map.items[i].key };
                jc_arr_push_locked(a, &kv, -1);
            }
        } else if (o->kind == JC_KIND_INTMAP) {
            for (size_t i = 0u; i < o->u.imap.len; i++) {
                JCVal kv = { .type = JC_VT_INT, .i = o->u.imap.items[i].key };
                jc_arr_push_locked(a, &kv, -1);
            }
        } else if (o->kind == JC_KIND_FORMMAP) {
            for (size_t i = 0u; i < o->u.fmap.len; i++) {
                JCVal kv = { .type = JC_VT_FORM, .form = o->u.fmap.items[i].key };
                jc_arr_push_locked(a, &kv, -1);
            }
        }
        out_snap->type = JC_VT_OBJ;
        out_snap->obj = aid;
        *out_temp_obj = 1;
        return 1;
    }
    if (strcasecmp(op, "@values") == 0) {
        int32_t aid = jc_alloc_locked(JC_KIND_ARRAY, 0);
        JCObj *a = jc_get_obj(aid);
        if (!a) return 0;
        size_t n = jc_obj_len_locked(o);
        for (size_t i = 0u; i < n; i++) jc_arr_push_locked(a, jc_obj_nth_val_locked(o, i), -1);
        out_snap->type = JC_VT_OBJ;
        out_snap->obj = aid;
        *out_temp_obj = 1;
        return 1;
    }
    int is_min = (strcasecmp(op, "@minNum") == 0 || strcasecmp(op, "@minInt") == 0 || strcasecmp(op, "@minFlt") == 0);
    int is_max = (strcasecmp(op, "@maxNum") == 0 || strcasecmp(op, "@maxInt") == 0 || strcasecmp(op, "@maxFlt") == 0);
    int is_sum = (strcasecmp(op, "@sum") == 0);
    if (is_min || is_max || is_sum) {
        size_t n = jc_obj_len_locked(o);
        double acc = 0.0;
        int any = 0, all_int = 1;
        for (size_t i = 0u; i < n; i++) {
            const JCVal *v = jc_obj_nth_val_locked(o, i);
            if (!v || (v->type != JC_VT_INT && v->type != JC_VT_FLOAT)) continue;
            if (v->type == JC_VT_FLOAT) all_int = 0;
            double dv = (v->type == JC_VT_INT) ? (double)v->i : (double)v->f;
            if (!any) { acc = dv; any = 1; }
            else if (is_sum) acc += dv;
            else if (is_min && dv < acc) acc = dv;
            else if (is_max && dv > acc) acc = dv;
        }
        if (!any) return 0;
        if (all_int && strstr(op, "Flt") == NULL) {
            out_snap->type = JC_VT_INT;
            out_snap->i = (int32_t)acc;
        } else {
            out_snap->type = JC_VT_FLOAT;
            out_snap->f = (float)acc;
        }
        return 1;
    }
    return 0;
}

static int jc_solve_get_locked(int32_t root_id, const char *path, JCVal *out_snap) {
    memset(out_snap, 0, sizeof(*out_snap));
    JCObj *cur_obj = jc_get_obj(root_id);
    if (!cur_obj) return 0;
    if (!path || !path[0] || (path[0] == '.' && path[1] == '\0')) {
        out_snap->type = JC_VT_OBJ;
        out_snap->obj = root_id;
        return 1;
    }
    JCPathSeg segs[32];
    int n = jc_parse_path(path, segs, 32);
    if (n <= 0) return 0;

    const JCVal *cur_val = NULL;
    for (int i = 0; i < n; i++) {
        if (!cur_obj) return 0;
        if (segs[i].is_op) {
            int temp = 0;
            JCVal op_res;
            memset(&op_res, 0, sizeof(op_res));
            if (!jc_solve_eval_op_locked(cur_obj, segs[i].key, &op_res, &temp)) return 0;
            if (i == n - 1) { *out_snap = op_res; return 1; }
            if (op_res.type != JC_VT_OBJ) return 0;
            cur_obj = jc_get_obj(op_res.obj);
            cur_val = NULL;
            continue;
        }
        if (segs[i].is_idx) {
            cur_val = jc_arr_get_locked(cur_obj, segs[i].idx);
        } else if (cur_obj->kind == JC_KIND_MAP) {
            size_t idx = jc_map_find_locked(cur_obj, segs[i].key);
            cur_val = (idx != (size_t)-1) ? &cur_obj->u.map.items[idx].val : NULL;
        } else if (cur_obj->kind == JC_KIND_INTMAP) {
            char *endp = NULL;
            long ik = strtol(segs[i].key, &endp, 0);
            if (!endp || *endp != '\0') return 0;
            size_t idx = jc_imap_find_locked(cur_obj, (int32_t)ik);
            cur_val = (idx != (size_t)-1) ? &cur_obj->u.imap.items[idx].val : NULL;
        } else {
            return 0;
        }
        if (!cur_val) return 0;
        cur_obj = (cur_val->type == JC_VT_OBJ) ? jc_get_obj(cur_val->obj) : NULL;
    }
    if (!cur_val) return 0;
    *out_snap = jc_snap_val_locked(cur_val);
    return 1;
}

static int jc_solve_set_locked(int32_t root_id, const char *path, const JCVal *val, int create_missing) {
    JCObj *cur = jc_get_obj(root_id);
    if (!cur || !path || !path[0]) return 0;
    JCPathSeg segs[32];
    int n = jc_parse_path(path, segs, 32);
    if (n <= 0) return 0;

    for (int i = 0; i < n - 1; i++) {
        const JCVal *found = NULL;
        if (segs[i].is_idx) {
            found = jc_arr_get_locked(cur, segs[i].idx);
        } else if (cur->kind == JC_KIND_MAP) {
            size_t idx = jc_map_find_locked(cur, segs[i].key);
            found = (idx != (size_t)-1) ? &cur->u.map.items[idx].val : NULL;
            if ((!found || found->type != JC_VT_OBJ) && create_missing) {
                JCKind mk = segs[i + 1].is_idx ? JC_KIND_ARRAY : JC_KIND_MAP;
                int32_t nid = jc_alloc_locked(mk, 0);
                if (!nid) return 0;
                JCVal nv = { .type = JC_VT_OBJ, .obj = nid };
                jc_map_set_locked(cur, segs[i].key, &nv);
                found = &cur->u.map.items[jc_map_find_locked(cur, segs[i].key)].val;
            }
        } else if (cur->kind == JC_KIND_INTMAP) {
            char *endp = NULL;
            long ik = strtol(segs[i].key, &endp, 0);
            if (!endp || *endp != '\0') return 0;
            size_t idx = jc_imap_find_locked(cur, (int32_t)ik);
            found = (idx != (size_t)-1) ? &cur->u.imap.items[idx].val : NULL;
            if ((!found || found->type != JC_VT_OBJ) && create_missing) {
                JCKind mk = segs[i + 1].is_idx ? JC_KIND_ARRAY : JC_KIND_MAP;
                int32_t nid = jc_alloc_locked(mk, 0);
                if (!nid) return 0;
                JCVal nv = { .type = JC_VT_OBJ, .obj = nid };
                jc_imap_set_locked(cur, (int32_t)ik, &nv);
                found = &cur->u.imap.items[jc_imap_find_locked(cur, (int32_t)ik)].val;
            }
        } else {
            return 0;
        }
        if (!found || found->type != JC_VT_OBJ) return 0;
        cur = jc_get_obj(found->obj);
        if (!cur) return 0;
    }

    if (segs[n - 1].is_idx) return jc_arr_set_locked(cur, segs[n - 1].idx, val);
    if (cur->kind == JC_KIND_MAP) return jc_map_set_locked(cur, segs[n - 1].key, val);
    if (cur->kind == JC_KIND_INTMAP) {
        char *endp = NULL;
        long ik = strtol(segs[n - 1].key, &endp, 0);
        if (!endp || *endp != '\0') return 0;
        return jc_imap_set_locked(cur, (int32_t)ik, val);
    }
    return 0;
}

// ---- JSON <-> JContainers Conversion (with Cycle Guard) -----------------------------------------

static SKSEJson *jc_val_to_json_locked(const JCVal *v, uint8_t *vis, size_t vis_n);

static SKSEJson *jc_obj_to_json_locked(int32_t id, uint8_t *vis, size_t vis_n) {
    JCObj *o = jc_get_obj(id);
    if (!o || (size_t)id >= vis_n) return skse_json_null();
    if (vis[id]) return skse_json_null();
    vis[id] = 1u;

    SKSEJson *res = NULL;
    char keybuf[320];
    if (o->kind == JC_KIND_ARRAY) {
        res = skse_json_array();
        for (size_t i = 0u; i < o->u.arr.len && res; i++) {
            skse_json_arr_push(res, jc_val_to_json_locked(&o->u.arr.items[i], vis, vis_n));
        }
    } else if (o->kind == JC_KIND_MAP) {
        res = skse_json_object();
        for (size_t i = 0u; i < o->u.map.len && res; i++) {
            skse_json_obj_set(res, o->u.map.items[i].key,
                              jc_val_to_json_locked(&o->u.map.items[i].val, vis, vis_n), 0);
        }
    } else if (o->kind == JC_KIND_INTMAP) {
        res = skse_json_object();
        for (size_t i = 0u; i < o->u.imap.len && res; i++) {
            snprintf(keybuf, sizeof(keybuf), "%d", (int)o->u.imap.items[i].key);
            skse_json_obj_set(res, keybuf,
                              jc_val_to_json_locked(&o->u.imap.items[i].val, vis, vis_n), 0);
        }
    } else if (o->kind == JC_KIND_FORMMAP) {
        res = skse_json_object();
        for (size_t i = 0u; i < o->u.fmap.len && res; i++) {
            skse_formref_encode_jc(&o->u.fmap.items[i].key, keybuf, sizeof(keybuf));
            if (!keybuf[0]) snprintf(keybuf, sizeof(keybuf), "__formData||0x0");
            skse_json_obj_set(res, keybuf,
                              jc_val_to_json_locked(&o->u.fmap.items[i].val, vis, vis_n), 0);
        }
    }
    vis[id] = 0u;
    return res ? res : skse_json_null();
}

static SKSEJson *jc_val_to_json_locked(const JCVal *v, uint8_t *vis, size_t vis_n) {
    if (!v || v->type == JC_VT_NONE) return skse_json_null();
    switch (v->type) {
    case JC_VT_INT:    return skse_json_int(v->i);
    case JC_VT_FLOAT:  return skse_json_float((double)v->f);
    case JC_VT_STRING: return skse_json_str(v->s);
    case JC_VT_FORM: {
        char buf[320];
        skse_formref_encode_jc(&v->form, buf, sizeof(buf));
        return buf[0] ? skse_json_str(buf) : skse_json_null();
    }
    case JC_VT_OBJ:
        return jc_obj_to_json_locked(v->obj, vis, vis_n);
    default:
        return skse_json_null();
    }
}

static JCVal jc_json_to_val_locked(const SKSEJson *j) {
    JCVal v;
    memset(&v, 0, sizeof(v));
    if (!j) return v;
    switch (skse_json_type(j)) {
    case SKSE_JSON_BOOL:
        v.type = JC_VT_INT;
        v.i = skse_json_as_bool(j, 0);
        break;
    case SKSE_JSON_INT:
        v.type = JC_VT_INT;
        v.i = (int32_t)skse_json_as_int(j, 0);
        break;
    case SKSE_JSON_FLOAT:
        v.type = JC_VT_FLOAT;
        v.f = (float)skse_json_as_float(j, 0.0);
        break;
    case SKSE_JSON_STRING: {
        const char *s = skse_json_as_str(j, "");
        SKSEFormRef fr;
        if (skse_formref_decode_jc(s, &fr)) {
            v.type = JC_VT_FORM;
            v.form = fr;
        } else {
            v.type = JC_VT_STRING;
            v.s = (char *)s; // temporary view for jc_*_set_locked
        }
        break;
    }
    case SKSE_JSON_ARRAY: {
        int32_t aid = jc_alloc_locked(JC_KIND_ARRAY, 0);
        JCObj *a = jc_get_obj(aid);
        if (a) {
            size_t n = skse_json_arr_len(j);
            for (size_t i = 0u; i < n; i++) {
                JCVal el = jc_json_to_val_locked(skse_json_arr_get(j, i));
                jc_arr_push_locked(a, &el, -1);
                if (el.type == JC_VT_OBJ && el.obj > 0) {
                    JCObj *ch = jc_get_obj(el.obj);
                    if (ch && ch->refcount > 1) ch->refcount--; // transfer ownership to array
                }
            }
            v.type = JC_VT_OBJ;
            v.obj = aid;
        }
        break;
    }
    case SKSE_JSON_OBJECT: {
        size_t n = skse_json_obj_len(j);
        int all_form = (n > 0u);
        for (size_t i = 0u; i < n && all_form; i++) {
            const char *k = skse_json_obj_key_at(j, i);
            if (!k || strncmp(k, "__formData|", 11) != 0) all_form = 0;
        }
        int32_t mid = jc_alloc_locked(all_form ? JC_KIND_FORMMAP : JC_KIND_MAP, 0);
        JCObj *m = jc_get_obj(mid);
        if (m) {
            for (size_t i = 0u; i < n; i++) {
                const char *k = skse_json_obj_key_at(j, i);
                JCVal val = jc_json_to_val_locked(skse_json_obj_val_at(j, i));
                if (all_form) {
                    SKSEFormRef kf = {0};
                    skse_formref_decode_jc(k, &kf);
                    jc_fmap_set_locked(m, &kf, &val);
                } else {
                    jc_map_set_locked(m, k, &val);
                }
                if (val.type == JC_VT_OBJ && val.obj > 0) {
                    JCObj *ch = jc_get_obj(val.obj);
                    if (ch && ch->refcount > 1) ch->refcount--;
                }
            }
            v.type = JC_VT_OBJ;
            v.obj = mid;
        }
        break;
    }
    default:
        break;
    }
    return v;
}

// ---- Deep / Shallow Copy ------------------------------------------------------------------------

static int32_t jc_copy_obj_locked(int32_t src_id, int deep, int32_t *remap, size_t remap_n) {
    JCObj *src = jc_get_obj(src_id);
    if (!src) return 0;
    if (deep && (size_t)src_id < remap_n && remap[src_id] > 0) return remap[src_id];

    int32_t dst_id = jc_alloc_locked(src->kind, 0);
    JCObj *dst = jc_get_obj(dst_id);
    if (!dst) return 0;
    if (deep && (size_t)src_id < remap_n) remap[src_id] = dst_id;

    size_t len = jc_obj_len_locked(src);
    for (size_t i = 0u; i < len; i++) {
        src = jc_get_obj(src_id); // re-fetch in case jc_alloc_locked realloced g_jc_objs
        dst = jc_get_obj(dst_id);
        const JCVal *sv = jc_obj_nth_val_locked(src, i);
        JCVal v = sv ? *sv : (JCVal){0};
        if (deep && v.type == JC_VT_OBJ && v.obj > 0) {
            v.obj = jc_copy_obj_locked(v.obj, 1, remap, remap_n);
            dst = jc_get_obj(dst_id);
            src = jc_get_obj(src_id);
        }
        if (src->kind == JC_KIND_ARRAY) {
            jc_arr_push_locked(dst, &v, -1);
        } else if (src->kind == JC_KIND_MAP) {
            jc_map_set_locked(dst, src->u.map.items[i].key, &v);
        } else if (src->kind == JC_KIND_INTMAP) {
            jc_imap_set_locked(dst, src->u.imap.items[i].key, &v);
        } else if (src->kind == JC_KIND_FORMMAP) {
            jc_fmap_set_locked(dst, &src->u.fmap.items[i].key, &v);
        }
        if (deep && sv && sv->type == JC_VT_OBJ && v.obj > 0) {
            JCObj *copied_child = jc_get_obj(v.obj);
            if (copied_child && copied_child->refcount > 1) copied_child->refcount--;
        }
    }
    return dst_id;
}

// ---- Path & Directory Helpers for JContainers / JValue ------------------------------------------

static void jc_user_dir(char *out, size_t out_sz) {
    char docs[768];
    skse_host_user_docs_dir(docs, sizeof(docs));
    snprintf(out, out_sz, "%s/My Games/Skyrim/JCUser/", docs);
}

static int jc_resolve_path(const char *in_path, int for_write, char *out, size_t out_sz) {
    if (!in_path || !in_path[0]) return 0;
    char udir[1024];
    jc_user_dir(udir, sizeof(udir));
    size_t ulen = strlen(udir);
    if (strncasecmp(in_path, udir, ulen) == 0) {
        char rel[512];
        if (skse_sanitize_rel_path(in_path + ulen, rel, sizeof(rel)) != 0) return 0;
        snprintf(out, out_sz, "%s%s", udir, rel);
        return 1;
    }
    char rel[512];
    if (skse_sanitize_rel_path(in_path, rel, sizeof(rel)) != 0) return 0;
    if (for_write) {
        if (strncasecmp(rel, "Data/", 5) == 0) snprintf(out, out_sz, "%s/%s", skse_host_game_root(), rel);
        else snprintf(out, out_sz, "%s%s", udir, rel);
        return 1;
    }
    struct stat st;
    snprintf(out, out_sz, "%s%s", udir, rel);
    if (stat(out, &st) == 0) return 1;
    if (mod_vfs_is_active()) {
        const char *sub = (strncasecmp(rel, "Data/", 5) == 0) ? (rel + 5) : rel;
        if (mod_vfs_resolve(sub, out, out_sz, NULL) && stat(out, &st) == 0) return 1;
    }
    snprintf(out, out_sz, "%s/%s", skse_host_game_root(), rel);
    if (stat(out, &st) == 0) return 1;
    snprintf(out, out_sz, "%s/Data/%s", skse_host_game_root(), rel);
    if (stat(out, &st) == 0) return 1;
    return 0;
}

// ---- Class: JContainers -------------------------------------------------------------------------

static void fn_JC_APIVersion(PapyrusCtx *ctx)     { skse_ctx_ret_int(ctx, JC_API_VERSION); }
static void fn_JC_featureVersion(PapyrusCtx *ctx) { skse_ctx_ret_int(ctx, JC_FEATURE_VERSION); }
static void fn_JC_isInstalled(PapyrusCtx *ctx)    { skse_ctx_ret_bool(ctx, 1); }

static void fn_JC_userDirectory(PapyrusCtx *ctx) {
    char udir[1024];
    jc_user_dir(udir, sizeof(udir));
    skse_host_mkdir_p(udir);
    skse_ctx_ret_str(ctx, udir);
}

static void fn_JC_fileExistsAtPath(PapyrusCtx *ctx) {
    char p[1400];
    skse_ctx_ret_bool(ctx, jc_resolve_path(skse_ctx_str(ctx, 0), 0, p, sizeof(p)));
}

static void fn_JC_removeFileAtPath(PapyrusCtx *ctx) {
    char p[1400];
    if (jc_resolve_path(skse_ctx_str(ctx, 0), 1, p, sizeof(p))) remove(p);
}

static void fn_JC_contentsOfDirectoryAtPath(PapyrusCtx *ctx) {
    const char *dir_in = skse_ctx_str(ctx, 0);
    const char *ext = skse_ctx_str(ctx, 1);
    char dp[1400];
    if (!jc_resolve_path(dir_in, 0, dp, sizeof(dp))) {
        skse_ctx_ret_str_arr(ctx, NULL, 0u);
        return;
    }
    DIR *d = opendir(dp);
    if (!d) { skse_ctx_ret_str_arr(ctx, NULL, 0u); return; }
    size_t elen = ext ? strlen(ext) : 0u;
    size_t cap = 32u, n = 0u;
    char **out = (char **)malloc(cap * sizeof(char *));
    struct dirent *de;
    while (out && (de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        if (elen > 0u) {
            size_t nl = strlen(de->d_name);
            if (nl < elen || strcasecmp(de->d_name + nl - elen, ext) != 0) continue;
        }
        if (n == cap) {
            cap *= 2u;
            char **np = (char **)realloc(out, cap * sizeof(char *));
            if (!np) break;
            out = np;
        }
        out[n++] = jc_strdup(de->d_name);
    }
    closedir(d);
    skse_ctx_ret_str_arr(ctx, (const char *const *)out, (uint32_t)n);
    for (size_t i = 0u; i < n; i++) free(out[i]);
    free(out);
}

// ---- Class: JValue ------------------------------------------------------------------------------

static void fn_JV_retain(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    const char *tag = skse_ctx_str(ctx, 1);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    if (o) {
        o->refcount++;
        o->ever_retained = 1u;
        if (tag && tag[0]) { free(o->tag); o->tag = jc_strdup(tag); }
    } else {
        id = 0;
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}

static void fn_JV_release(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    int32_t rem = 0;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    if (o && !o->pinned) {
        if (o->refcount > 0) o->refcount--;
        rem = o->refcount;
        if (o->refcount <= 0) jc_obj_destroy_locked(o);
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, rem);
}

static void fn_JV_releaseAndZero(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    if (o && !o->pinned) {
        if (o->refcount > 0) o->refcount--;
        if (o->refcount <= 0) jc_obj_destroy_locked(o);
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, 0);
}

static void fn_JV_zeroLifetime(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    if (o && !o->pinned && o->refcount <= 0) {
        jc_obj_destroy_locked(o);
        id = 0;
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}

static void fn_JV_addToPool(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    const char *pool = skse_ctx_str(ctx, 1);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    if (o && pool && pool[0]) {
        free(o->pool);
        o->pool = jc_strdup(pool);
    } else if (!o) {
        id = 0;
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}

static void fn_JV_cleanPool(PapyrusCtx *ctx) {
    const char *pool = skse_ctx_str(ctx, 0);
    if (!pool || !pool[0]) return;
    pthread_mutex_lock(&g_jc_lock);
    for (size_t i = 0u; i < g_jc_cap; i++) {
        JCObj *o = &g_jc_objs[i];
        if (o->kind != JC_KIND_FREE && !o->pinned && o->pool && strcasecmp(o->pool, pool) == 0) {
            if (o->refcount <= 0) jc_obj_destroy_locked(o);
            else { free(o->pool); o->pool = NULL; }
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static void fn_JV_releaseObjectsWithTag(PapyrusCtx *ctx) {
    const char *tag = skse_ctx_str(ctx, 0);
    if (!tag || !tag[0]) return;
    pthread_mutex_lock(&g_jc_lock);
    for (size_t i = 0u; i < g_jc_cap; i++) {
        JCObj *o = &g_jc_objs[i];
        if (o->kind != JC_KIND_FREE && !o->pinned && o->tag && strcasecmp(o->tag, tag) == 0) {
            if (o->refcount > 0) o->refcount--;
            if (o->refcount <= 0) jc_obj_destroy_locked(o);
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static void fn_JV_isExists(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    int ok = (jc_get_obj(id) != NULL);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_bool(ctx, ok);
}
static void jc_is_kind(PapyrusCtx *ctx, JCKind want) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    int ok = (o && o->kind == want);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_bool(ctx, ok);
}
static void fn_JV_isArray(PapyrusCtx *c)      { jc_is_kind(c, JC_KIND_ARRAY); }
static void fn_JV_isMap(PapyrusCtx *c)        { jc_is_kind(c, JC_KIND_MAP); }
static void fn_JV_isFormMap(PapyrusCtx *c)    { jc_is_kind(c, JC_KIND_FORMMAP); }
static void fn_JV_isIntegerMap(PapyrusCtx *c) { jc_is_kind(c, JC_KIND_INTMAP); }

static void fn_JV_empty(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    int emp = (!o || jc_obj_len_locked(o) == 0u);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_bool(ctx, emp);
}
static void fn_JV_count(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    int32_t cnt = o ? (int32_t)jc_obj_len_locked(o) : 0;
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, cnt);
}
static void fn_JV_clear(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *o = jc_get_obj(id);
    if (o) jc_obj_clear_contents_locked(o);
    pthread_mutex_unlock(&g_jc_lock);
}

static void fn_JV_readFromFile(PapyrusCtx *ctx) {
    char p[1400];
    if (!jc_resolve_path(skse_ctx_str(ctx, 0), 0, p, sizeof(p))) {
        skse_ctx_ret_int(ctx, 0);
        return;
    }
    SKSEJson *j = skse_json_load_file(p, NULL, 0u);
    if (!j) { skse_ctx_ret_int(ctx, 0); return; }
    pthread_mutex_lock(&g_jc_lock);
    JCVal v = jc_json_to_val_locked(j);
    pthread_mutex_unlock(&g_jc_lock);
    skse_json_free(j);
    skse_ctx_ret_int(ctx, (v.type == JC_VT_OBJ) ? v.obj : 0);
}

static void fn_JV_readFromDirectory(PapyrusCtx *ctx) {
    const char *dir_in = skse_ctx_str(ctx, 0);
    const char *ext = skse_ctx_str(ctx, 1);
    char dp[1400];
    if (!jc_resolve_path(dir_in, 0, dp, sizeof(dp))) { skse_ctx_ret_int(ctx, 0); return; }
    DIR *d = opendir(dp);
    if (!d) { skse_ctx_ret_int(ctx, 0); return; }
    size_t elen = ext ? strlen(ext) : 0u;
    pthread_mutex_lock(&g_jc_lock);
    int32_t mid = jc_alloc_locked(JC_KIND_MAP, 0);
    struct dirent *de;
    while (mid > 0 && (de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        size_t nl = strlen(de->d_name);
        if (elen > 0u && (nl < elen || strcasecmp(de->d_name + nl - elen, ext) != 0)) continue;
        char fp[1600];
        int written = snprintf(fp, sizeof(fp), "%s/%s", dp, de->d_name);
        if (written < 0 || (size_t)written >= sizeof(fp)) continue;
        SKSEJson *j = skse_json_load_file(fp, NULL, 0u);
        if (j) {
            JCVal fv = jc_json_to_val_locked(j);
            skse_json_free(j);
            JCObj *m = jc_get_obj(mid);
            if (m && fv.type == JC_VT_OBJ) {
                jc_map_set_locked(m, de->d_name, &fv);
                JCObj *ch = jc_get_obj(fv.obj);
                if (ch && ch->refcount > 1) ch->refcount--;
            }
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    closedir(d);
    skse_ctx_ret_int(ctx, mid);
}

static void fn_JV_objectFromPrototype(PapyrusCtx *ctx) {
    SKSEJson *j = skse_json_parse(skse_ctx_str(ctx, 0), NULL, 0u);
    if (!j) { skse_ctx_ret_int(ctx, 0); return; }
    pthread_mutex_lock(&g_jc_lock);
    JCVal v = jc_json_to_val_locked(j);
    pthread_mutex_unlock(&g_jc_lock);
    skse_json_free(j);
    skse_ctx_ret_int(ctx, (v.type == JC_VT_OBJ) ? v.obj : 0);
}

static void fn_JV_writeToFile(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    char p[1400];
    if (!jc_resolve_path(skse_ctx_str(ctx, 1), 1, p, sizeof(p))) return;
    pthread_mutex_lock(&g_jc_lock);
    size_t vis_n = g_jc_cap + 1u;
    uint8_t *vis = (uint8_t *)calloc(vis_n, 1u);
    SKSEJson *j = vis ? jc_obj_to_json_locked(id, vis, vis_n) : NULL;
    free(vis);
    pthread_mutex_unlock(&g_jc_lock);
    if (j) {
        skse_json_save_file(p, j, 1);
        skse_json_free(j);
    }
}

static void jc_do_copy(PapyrusCtx *ctx, int deep) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    size_t rn = g_jc_cap + 1u;
    int32_t *remap = deep ? (int32_t *)calloc(rn, sizeof(int32_t)) : NULL;
    int32_t copy_id = (!deep || remap) ? jc_copy_obj_locked(id, deep, remap, rn) : 0;
    free(remap);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, copy_id);
}
static void fn_JV_shallowCopy(PapyrusCtx *c) { jc_do_copy(c, 0); }
static void fn_JV_deepCopy(PapyrusCtx *c)    { jc_do_copy(c, 1); }

static void fn_JV_hasPath(PapyrusCtx *ctx) {
    JCVal snap;
    pthread_mutex_lock(&g_jc_lock);
    int ok = jc_solve_get_locked(skse_ctx_int(ctx, 0, 0), skse_ctx_str(ctx, 1), &snap);
    pthread_mutex_unlock(&g_jc_lock);
    jc_free_snap(&snap);
    skse_ctx_ret_bool(ctx, ok);
}

static void fn_JV_solvedValueType(PapyrusCtx *ctx) {
    JCVal snap;
    pthread_mutex_lock(&g_jc_lock);
    int ok = jc_solve_get_locked(skse_ctx_int(ctx, 0, 0), skse_ctx_str(ctx, 1), &snap);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, ok ? (int32_t)snap.type : 0);
    jc_free_snap(&snap);
}

static void jc_solve_ret(PapyrusCtx *ctx, JCValType want) {
    JCVal snap;
    pthread_mutex_lock(&g_jc_lock);
    int ok = jc_solve_get_locked(skse_ctx_int(ctx, 0, 0), skse_ctx_str(ctx, 1), &snap);
    pthread_mutex_unlock(&g_jc_lock);
    jc_ret_val_unlocked(ctx, want, &snap, ok, 2);
    jc_free_snap(&snap);
}
static void fn_JV_solveInt(PapyrusCtx *c)  { jc_solve_ret(c, JC_VT_INT); }
static void fn_JV_solveFlt(PapyrusCtx *c)  { jc_solve_ret(c, JC_VT_FLOAT); }
static void fn_JV_solveStr(PapyrusCtx *c)  { jc_solve_ret(c, JC_VT_STRING); }
static void fn_JV_solveObj(PapyrusCtx *c)  { jc_solve_ret(c, JC_VT_OBJ); }
static void fn_JV_solveForm(PapyrusCtx *c) { jc_solve_ret(c, JC_VT_FORM); }

static void jc_solve_set(PapyrusCtx *ctx, JCValType vt) {
    JCVal v = jc_ctx_arg_val(ctx, vt, 2);
    int cm = skse_ctx_bool(ctx, 3, 0);
    pthread_mutex_lock(&g_jc_lock);
    int ok = jc_solve_set_locked(skse_ctx_int(ctx, 0, 0), skse_ctx_str(ctx, 1), &v, cm);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_bool(ctx, ok);
}
static void fn_JV_solveIntSetter(PapyrusCtx *c)  { jc_solve_set(c, JC_VT_INT); }
static void fn_JV_solveFltSetter(PapyrusCtx *c)  { jc_solve_set(c, JC_VT_FLOAT); }
static void fn_JV_solveStrSetter(PapyrusCtx *c)  { jc_solve_set(c, JC_VT_STRING); }
static void fn_JV_solveObjSetter(PapyrusCtx *c)  { jc_solve_set(c, JC_VT_OBJ); }
static void fn_JV_solveFormSetter(PapyrusCtx *c) { jc_solve_set(c, JC_VT_FORM); }

static void fn_JV_enableAPILog(PapyrusCtx *ctx) { (void)ctx; }
static void fn_JV_evalLuaFlt(PapyrusCtx *ctx)  { skse_ctx_ret_float(ctx, skse_ctx_float(ctx, 2, 0.0f)); }
static void fn_JV_evalLuaInt(PapyrusCtx *ctx)  { skse_ctx_ret_int(ctx, skse_ctx_int(ctx, 2, 0)); }
static void fn_JV_evalLuaStr(PapyrusCtx *ctx)  { skse_ctx_ret_str(ctx, skse_ctx_str(ctx, 2)); }
static void fn_JV_evalLuaObj(PapyrusCtx *ctx)  { skse_ctx_ret_int(ctx, skse_ctx_int(ctx, 2, 0)); }
static void fn_JV_evalLuaForm(PapyrusCtx *ctx) { skse_ctx_ret_form(ctx, skse_ctx_form(ctx, 2)); }

// ---- Class: JArray ------------------------------------------------------------------------------

static void fn_JA_object(PapyrusCtx *ctx) {
    pthread_mutex_lock(&g_jc_lock);
    int32_t id = jc_alloc_locked(JC_KIND_ARRAY, 0);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}

static void fn_JA_objectWithSize(PapyrusCtx *ctx) {
    int32_t sz = skse_ctx_int(ctx, 0, 0);
    if (sz < 0) sz = 0;
    if (sz > 65536) sz = 65536;
    pthread_mutex_lock(&g_jc_lock);
    int32_t id = jc_alloc_locked(JC_KIND_ARRAY, 0);
    JCObj *a = jc_get_obj(id);
    JCVal none = {0};
    for (int32_t i = 0; i < sz && a; i++) jc_arr_push_locked(a, &none, -1);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}

static void jc_arr_from_papyrus(PapyrusCtx *ctx, JCValType vt) {
    uint32_t len = 0u;
    uint32_t parr = skse_ctx_arr(ctx, 0, &len);
    pthread_mutex_lock(&g_jc_lock);
    int32_t id = jc_alloc_locked(JC_KIND_ARRAY, 0);
    JCObj *a = jc_get_obj(id);
    for (uint32_t i = 0u; i < len && a; i++) {
        JCVal v = {0};
        v.type = vt;
        if (vt == JC_VT_INT)         v.i = skse_arr_int(parr, i, 0);
        else if (vt == JC_VT_FLOAT)  v.f = skse_arr_float(parr, i, 0.0f);
        else if (vt == JC_VT_STRING) v.s = (char *)skse_arr_str(parr, i);
        else if (vt == JC_VT_FORM)   v.form = skse_formref_from_ptr(skse_arr_form(ctx, parr, i));
        jc_arr_push_locked(a, &v, -1);
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}
static void fn_JA_objectWithInts(PapyrusCtx *c)     { jc_arr_from_papyrus(c, JC_VT_INT); }
static void fn_JA_objectWithFloats(PapyrusCtx *c)   { jc_arr_from_papyrus(c, JC_VT_FLOAT); }
static void fn_JA_objectWithStrings(PapyrusCtx *c)  { jc_arr_from_papyrus(c, JC_VT_STRING); }
static void fn_JA_objectWithBooleans(PapyrusCtx *c) { jc_arr_from_papyrus(c, JC_VT_INT); }
static void fn_JA_objectWithForms(PapyrusCtx *c)    { jc_arr_from_papyrus(c, JC_VT_FORM); }

static void fn_JA_subArray(PapyrusCtx *ctx) {
    int32_t src_id = skse_ctx_int(ctx, 0, 0);
    int32_t s = skse_ctx_int(ctx, 1, 0), e = skse_ctx_int(ctx, 2, -1);
    pthread_mutex_lock(&g_jc_lock);
    int32_t dst_id = jc_alloc_locked(JC_KIND_ARRAY, 0);
    JCObj *src = jc_get_obj(src_id);
    JCObj *dst = jc_get_obj(dst_id);
    if (src && src->kind == JC_KIND_ARRAY && dst && src->u.arr.len > 0u) {
        int32_t len = (int32_t)src->u.arr.len;
        if (s < 0) s = 0;
        if (e < 0 || e > len) e = len;
        for (int32_t i = s; i < e; i++) jc_arr_push_locked(dst, &src->u.arr.items[i], -1);
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, dst_id);
}

static void fn_JA_addFromArray(PapyrusCtx *ctx) {
    int32_t dst_id = skse_ctx_int(ctx, 0, 0), src_id = skse_ctx_int(ctx, 1, 0);
    int32_t at = skse_ctx_int(ctx, 2, -1);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *dst = jc_get_obj(dst_id), *src = jc_get_obj(src_id);
    if (dst && dst->kind == JC_KIND_ARRAY && src && src->kind == JC_KIND_ARRAY) {
        size_t n = src->u.arr.len;
        for (size_t i = 0u; i < n; i++) {
            jc_arr_push_locked(dst, &src->u.arr.items[i], at >= 0 ? (at + (int32_t)i) : -1);
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static void fn_JA_addFromFormList(PapyrusCtx *ctx) {
    int32_t dst_id = skse_ctx_int(ctx, 0, 0);
    uint32_t flist = skse_ctx_form(ctx, 1);
    int32_t at = skse_ctx_int(ctx, 2, -1);
    if (!skse_valid_ptr(flist) || MEM[flist + 0x12u] != 0x5Bu) return;
    // BGSListForm: tArray<TESForm*> { ptr +0x14, count +0x1C }
    uint32_t ptr = G32(flist + 0x14u), cnt = G32(flist + 0x1Cu);
    if (!skse_valid_ptr(ptr) || cnt > 4096u) return;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *dst = jc_get_obj(dst_id);
    if (dst && dst->kind == JC_KIND_ARRAY) {
        for (uint32_t i = 0u; i < cnt; i++) {
            uint32_t f = G32(ptr + i * 4u);
            JCVal v = { .type = JC_VT_FORM, .form = skse_formref_from_ptr(f) };
            jc_arr_push_locked(dst, &v, at >= 0 ? (at + (int32_t)i) : -1);
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static void jc_arr_get_fn(PapyrusCtx *ctx, JCValType want) {
    int32_t id = skse_ctx_int(ctx, 0, 0), idx = skse_ctx_int(ctx, 1, 0);
    JCVal snap = {0};
    int ok = 0;
    pthread_mutex_lock(&g_jc_lock);
    const JCVal *v = jc_arr_get_locked(jc_get_obj(id), idx);
    if (v) { snap = jc_snap_val_locked(v); ok = 1; }
    pthread_mutex_unlock(&g_jc_lock);
    jc_ret_val_unlocked(ctx, want, &snap, ok, 2);
    jc_free_snap(&snap);
}
static void fn_JA_getInt(PapyrusCtx *c)  { jc_arr_get_fn(c, JC_VT_INT); }
static void fn_JA_getFlt(PapyrusCtx *c)  { jc_arr_get_fn(c, JC_VT_FLOAT); }
static void fn_JA_getStr(PapyrusCtx *c)  { jc_arr_get_fn(c, JC_VT_STRING); }
static void fn_JA_getObj(PapyrusCtx *c)  { jc_arr_get_fn(c, JC_VT_OBJ); }
static void fn_JA_getForm(PapyrusCtx *c) { jc_arr_get_fn(c, JC_VT_FORM); }

static void jc_arr_as_papyrus(PapyrusCtx *ctx, JCValType vt) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    size_t n = (a && a->kind == JC_KIND_ARRAY) ? a->u.arr.len : 0u;
    if (n > 4096u) n = 4096u;
    JCVal *snap = n ? (JCVal *)calloc(n, sizeof(JCVal)) : NULL;
    for (size_t i = 0u; i < n && snap; i++) snap[i] = jc_snap_val_locked(&a->u.arr.items[i]);
    pthread_mutex_unlock(&g_jc_lock);

    if (vt == JC_VT_INT) {
        int32_t *v = n ? (int32_t *)malloc(n * sizeof(int32_t)) : NULL;
        for (size_t i = 0u; i < n && v && snap; i++) {
            v[i] = (snap[i].type == JC_VT_INT) ? snap[i].i : (snap[i].type == JC_VT_FLOAT ? (int32_t)snap[i].f : 0);
        }
        skse_ctx_ret_int_arr(ctx, v, (uint32_t)n);
        free(v);
    } else if (vt == JC_VT_FLOAT) {
        float *v = n ? (float *)malloc(n * sizeof(float)) : NULL;
        for (size_t i = 0u; i < n && v && snap; i++) {
            v[i] = (snap[i].type == JC_VT_FLOAT) ? snap[i].f : (snap[i].type == JC_VT_INT ? (float)snap[i].i : 0.0f);
        }
        skse_ctx_ret_flt_arr(ctx, v, (uint32_t)n);
        free(v);
    } else if (vt == JC_VT_STRING) {
        const char **v = n ? (const char **)malloc(n * sizeof(const char *)) : NULL;
        for (size_t i = 0u; i < n && v && snap; i++) {
            v[i] = (snap[i].type == JC_VT_STRING && snap[i].s) ? snap[i].s : "";
        }
        skse_ctx_ret_str_arr(ctx, v, (uint32_t)n);
        free((void *)v);
    } else {
        uint32_t *v = n ? (uint32_t *)malloc(n * sizeof(uint32_t)) : NULL;
        for (size_t i = 0u; i < n && v && snap; i++) {
            v[i] = (snap[i].type == JC_VT_FORM) ? skse_formref_resolve_ptr(ctx->c, &snap[i].form) : 0u;
        }
        skse_ctx_ret_form_arr(ctx, 0u, v, (uint32_t)n);
        free(v);
    }
    if (snap) {
        for (size_t i = 0u; i < n; i++) jc_free_snap(&snap[i]);
        free(snap);
    }
}
static void fn_JA_asIntArray(PapyrusCtx *c)    { jc_arr_as_papyrus(c, JC_VT_INT); }
static void fn_JA_asFloatArray(PapyrusCtx *c)  { jc_arr_as_papyrus(c, JC_VT_FLOAT); }
static void fn_JA_asStringArray(PapyrusCtx *c) { jc_arr_as_papyrus(c, JC_VT_STRING); }
static void fn_JA_asFormArray(PapyrusCtx *c)   { jc_arr_as_papyrus(c, JC_VT_FORM); }

static int jc_val_equal(const JCVal *a, const JCVal *b) {
    if (!a || !b) return 0;
    if ((a->type == JC_VT_INT || a->type == JC_VT_FLOAT) &&
        (b->type == JC_VT_INT || b->type == JC_VT_FLOAT)) {
        double da = (a->type == JC_VT_INT) ? (double)a->i : (double)a->f;
        double db = (b->type == JC_VT_INT) ? (double)b->i : (double)b->f;
        return fabs(da - db) < 1e-6;
    }
    if (a->type != b->type) return 0;
    switch (a->type) {
    case JC_VT_NONE:   return 1;
    case JC_VT_STRING: return strcasecmp(a->s ? a->s : "", b->s ? b->s : "") == 0;
    case JC_VT_OBJ:    return a->obj == b->obj;
    case JC_VT_FORM:   return skse_formref_equal(&a->form, &b->form);
    default:           return 0;
    }
}

static void jc_arr_find_fn(PapyrusCtx *ctx, JCValType vt) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    JCVal target = jc_ctx_arg_val(ctx, vt, 1);
    int32_t start = skse_ctx_int(ctx, 2, 0);
    int32_t pos = -1;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    if (a && a->kind == JC_KIND_ARRAY) {
        int32_t len = (int32_t)a->u.arr.len;
        if (start < 0) start += len;
        if (start < 0) start = 0;
        for (int32_t i = start; i < len; i++) {
            if (jc_val_equal(&a->u.arr.items[i], &target)) { pos = i; break; }
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, pos);
}
static void fn_JA_findInt(PapyrusCtx *c)  { jc_arr_find_fn(c, JC_VT_INT); }
static void fn_JA_findFlt(PapyrusCtx *c)  { jc_arr_find_fn(c, JC_VT_FLOAT); }
static void fn_JA_findStr(PapyrusCtx *c)  { jc_arr_find_fn(c, JC_VT_STRING); }
static void fn_JA_findObj(PapyrusCtx *c)  { jc_arr_find_fn(c, JC_VT_OBJ); }
static void fn_JA_findForm(PapyrusCtx *c) { jc_arr_find_fn(c, JC_VT_FORM); }

static void jc_arr_set_fn(PapyrusCtx *ctx, JCValType vt) {
    int32_t id = skse_ctx_int(ctx, 0, 0), idx = skse_ctx_int(ctx, 1, 0);
    JCVal v = jc_ctx_arg_val(ctx, vt, 2);
    pthread_mutex_lock(&g_jc_lock);
    jc_arr_set_locked(jc_get_obj(id), idx, &v);
    pthread_mutex_unlock(&g_jc_lock);
}
static void fn_JA_setInt(PapyrusCtx *c)  { jc_arr_set_fn(c, JC_VT_INT); }
static void fn_JA_setFlt(PapyrusCtx *c)  { jc_arr_set_fn(c, JC_VT_FLOAT); }
static void fn_JA_setStr(PapyrusCtx *c)  { jc_arr_set_fn(c, JC_VT_STRING); }
static void fn_JA_setObj(PapyrusCtx *c)  { jc_arr_set_fn(c, JC_VT_OBJ); }
static void fn_JA_setForm(PapyrusCtx *c) { jc_arr_set_fn(c, JC_VT_FORM); }

static void jc_arr_add_fn(PapyrusCtx *ctx, JCValType vt) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    JCVal v = jc_ctx_arg_val(ctx, vt, 1);
    int32_t at = skse_ctx_int(ctx, 2, -1);
    pthread_mutex_lock(&g_jc_lock);
    jc_arr_push_locked(jc_get_obj(id), &v, at);
    pthread_mutex_unlock(&g_jc_lock);
}
static void fn_JA_addInt(PapyrusCtx *c)  { jc_arr_add_fn(c, JC_VT_INT); }
static void fn_JA_addFlt(PapyrusCtx *c)  { jc_arr_add_fn(c, JC_VT_FLOAT); }
static void fn_JA_addStr(PapyrusCtx *c)  { jc_arr_add_fn(c, JC_VT_STRING); }
static void fn_JA_addObj(PapyrusCtx *c)  { jc_arr_add_fn(c, JC_VT_OBJ); }
static void fn_JA_addForm(PapyrusCtx *c) { jc_arr_add_fn(c, JC_VT_FORM); }

static void fn_JA_eraseIndex(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0), idx = skse_ctx_int(ctx, 1, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    if (a && a->kind == JC_KIND_ARRAY) {
        int32_t len = (int32_t)a->u.arr.len;
        if (idx < 0) idx += len;
        if (idx >= 0 && idx < len) {
            jc_val_clear_locked(&a->u.arr.items[idx]);
            if (idx + 1 < len) {
                memmove(&a->u.arr.items[idx], &a->u.arr.items[idx + 1],
                        (size_t)(len - idx - 1) * sizeof(JCVal));
            }
            a->u.arr.len--;
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static void fn_JA_eraseRange(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0), s = skse_ctx_int(ctx, 1, 0), e = skse_ctx_int(ctx, 2, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    if (a && a->kind == JC_KIND_ARRAY && a->u.arr.len > 0u) {
        int32_t len = (int32_t)a->u.arr.len;
        if (s < 0) s = 0;
        if (e < 0 || e > len) e = len;
        if (s < e) {
            for (int32_t i = s; i < e; i++) jc_val_clear_locked(&a->u.arr.items[i]);
            if (e < len) {
                memmove(&a->u.arr.items[s], &a->u.arr.items[e],
                        (size_t)(len - e) * sizeof(JCVal));
            }
            a->u.arr.len -= (size_t)(e - s);
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static void fn_JA_valueType(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0), idx = skse_ctx_int(ctx, 1, 0);
    pthread_mutex_lock(&g_jc_lock);
    const JCVal *v = jc_arr_get_locked(jc_get_obj(id), idx);
    int32_t vt = v ? (int32_t)v->type : 0;
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, vt);
}

static void fn_JA_swapItems(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0), i1 = skse_ctx_int(ctx, 1, 0), i2 = skse_ctx_int(ctx, 2, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    if (a && a->kind == JC_KIND_ARRAY) {
        int32_t len = (int32_t)a->u.arr.len;
        if (i1 < 0) i1 += len;
        if (i2 < 0) i2 += len;
        if (i1 >= 0 && i1 < len && i2 >= 0 && i2 < len && i1 != i2) {
            JCVal tmp = a->u.arr.items[i1];
            a->u.arr.items[i1] = a->u.arr.items[i2];
            a->u.arr.items[i2] = tmp;
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static int jc_val_cmp(const void *pa, const void *pb) {
    const JCVal *a = (const JCVal *)pa, *b = (const JCVal *)pb;
    if ((a->type == JC_VT_INT || a->type == JC_VT_FLOAT) &&
        (b->type == JC_VT_INT || b->type == JC_VT_FLOAT)) {
        double da = (a->type == JC_VT_INT) ? (double)a->i : (double)a->f;
        double db = (b->type == JC_VT_INT) ? (double)b->i : (double)b->f;
        return (da > db) - (da < db);
    }
    if (a->type != b->type) return (a->type > b->type) - (a->type < b->type);
    if (a->type == JC_VT_STRING) return strcasecmp(a->s ? a->s : "", b->s ? b->s : "");
    if (a->type == JC_VT_OBJ) return (a->obj > b->obj) - (a->obj < b->obj);
    if (a->type == JC_VT_FORM) {
        uint32_t fa = a->form.form_id, fb = b->form.form_id;
        return (fa > fb) - (fa < fb);
    }
    return 0;
}

static void fn_JA_sort(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    if (a && a->kind == JC_KIND_ARRAY && a->u.arr.len > 1u) {
        qsort(a->u.arr.items, a->u.arr.len, sizeof(JCVal), jc_val_cmp);
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, a ? id : 0);
}

static void fn_JA_unique(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    if (a && a->kind == JC_KIND_ARRAY && a->u.arr.len > 1u) {
        size_t out_n = 0u;
        for (size_t i = 0u; i < a->u.arr.len; i++) {
            int seen = 0;
            for (size_t j = 0u; j < out_n && !seen; j++) {
                seen = jc_val_equal(&a->u.arr.items[j], &a->u.arr.items[i]);
            }
            if (seen) {
                jc_val_clear_locked(&a->u.arr.items[i]);
            } else {
                if (out_n != i) a->u.arr.items[out_n] = a->u.arr.items[i];
                out_n++;
            }
        }
        a->u.arr.len = out_n;
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, a ? id : 0);
}

static void fn_JA_reverse(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    if (a && a->kind == JC_KIND_ARRAY && a->u.arr.len > 1u) {
        for (size_t i = 0u, j = a->u.arr.len - 1u; i < j; i++, j--) {
            JCVal tmp = a->u.arr.items[i];
            a->u.arr.items[i] = a->u.arr.items[j];
            a->u.arr.items[j] = tmp;
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, a ? id : 0);
}

static void jc_write_to_parray(PapyrusCtx *ctx, JCValType vt) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    uint32_t dst_len = 0u;
    uint32_t dst_arr = skse_ctx_arr(ctx, 1, &dst_len);
    int32_t write_at = skse_ctx_int(ctx, 2, 0);
    int32_t stop_at  = skse_ctx_int(ctx, 3, -1);
    int32_t read_idx = skse_ctx_int(ctx, 4, 0);
    if (!dst_arr || dst_len == 0u || write_at < 0 || read_idx < 0) {
        skse_ctx_ret_bool(ctx, 0);
        return;
    }
    if (stop_at < 0 || (uint32_t)stop_at > dst_len) stop_at = (int32_t)dst_len;
    if (write_at > stop_at) { skse_ctx_ret_bool(ctx, 0); return; }

    pthread_mutex_lock(&g_jc_lock);
    JCObj *a = jc_get_obj(id);
    if (!a || a->kind != JC_KIND_ARRAY) {
        pthread_mutex_unlock(&g_jc_lock);
        skse_ctx_ret_bool(ctx, 0);
        return;
    }
    size_t n = (size_t)(stop_at - write_at);
    JCVal *snap = n ? (JCVal *)calloc(n, sizeof(JCVal)) : NULL;
    for (size_t k = 0u; k < n && snap; k++) {
        size_t r = (size_t)read_idx + k;
        if (r < a->u.arr.len) snap[k] = jc_snap_val_locked(&a->u.arr.items[r]);
    }
    pthread_mutex_unlock(&g_jc_lock);

    for (size_t k = 0u; k < n && snap; k++) {
        uint32_t di = (uint32_t)(write_at + (int32_t)k);
        if (vt == JC_VT_INT) {
            int32_t def = skse_ctx_int(ctx, 5, 0);
            int32_t v = (snap[k].type == JC_VT_INT) ? snap[k].i : (snap[k].type == JC_VT_FLOAT ? (int32_t)snap[k].f : def);
            skse_arr_set_int(ctx, dst_arr, di, v);
        } else if (vt == JC_VT_FLOAT) {
            float def = skse_ctx_float(ctx, 5, 0.0f);
            float v = (snap[k].type == JC_VT_FLOAT) ? snap[k].f : (snap[k].type == JC_VT_INT ? (float)snap[k].i : def);
            skse_arr_set_float(ctx, dst_arr, di, v);
        } else if (vt == JC_VT_STRING) {
            const char *def = skse_ctx_str(ctx, 5);
            const char *v = (snap[k].type == JC_VT_STRING && snap[k].s) ? snap[k].s : def;
            skse_arr_set_str(ctx, dst_arr, di, v);
        } else {
            uint32_t def = skse_ctx_form(ctx, 5);
            uint32_t v = (snap[k].type == JC_VT_FORM) ? skse_formref_resolve_ptr(ctx->c, &snap[k].form) : def;
            skse_arr_set_form(ctx, dst_arr, di, v);
        }
        jc_free_snap(&snap[k]);
    }
    free(snap);
    skse_ctx_ret_bool(ctx, 1);
}
static void fn_JA_writeToIntegerPArray(PapyrusCtx *c) { jc_write_to_parray(c, JC_VT_INT); }
static void fn_JA_writeToFloatPArray(PapyrusCtx *c)   { jc_write_to_parray(c, JC_VT_FLOAT); }
static void fn_JA_writeToStringPArray(PapyrusCtx *c)  { jc_write_to_parray(c, JC_VT_STRING); }
static void fn_JA_writeToFormPArray(PapyrusCtx *c)    { jc_write_to_parray(c, JC_VT_FORM); }

// ---- Classes: JMap / JIntMap / JFormMap ---------------------------------------------------------

static void fn_JM_object(PapyrusCtx *ctx) {
    pthread_mutex_lock(&g_jc_lock); int32_t id = jc_alloc_locked(JC_KIND_MAP, 0); pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}
static void fn_JIM_object(PapyrusCtx *ctx) {
    pthread_mutex_lock(&g_jc_lock); int32_t id = jc_alloc_locked(JC_KIND_INTMAP, 0); pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}
static void fn_JFM_object(PapyrusCtx *ctx) {
    pthread_mutex_lock(&g_jc_lock); int32_t id = jc_alloc_locked(JC_KIND_FORMMAP, 0); pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, id);
}

static void jc_map_get_fn(PapyrusCtx *ctx, JCKind kind, JCValType want) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    JCVal snap = {0};
    int ok = 0;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == kind) {
        size_t idx = (size_t)-1;
        if (kind == JC_KIND_MAP) idx = jc_map_find_locked(m, skse_ctx_str(ctx, 1));
        else if (kind == JC_KIND_INTMAP) idx = jc_imap_find_locked(m, skse_ctx_int(ctx, 1, 0));
        else { SKSEFormRef fr = skse_formref_from_ptr(skse_ctx_form(ctx, 1)); idx = jc_fmap_find_locked(m, &fr); }
        if (idx != (size_t)-1) {
            const JCVal *v = jc_obj_nth_val_locked(m, idx);
            if (v) { snap = jc_snap_val_locked(v); ok = 1; }
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    jc_ret_val_unlocked(ctx, want, &snap, ok, 2);
    jc_free_snap(&snap);
}

static void jc_map_set_fn(PapyrusCtx *ctx, JCKind kind, JCValType vt) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    JCVal val = jc_ctx_arg_val(ctx, vt, 2);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == kind) {
        if (kind == JC_KIND_MAP) jc_map_set_locked(m, skse_ctx_str(ctx, 1), &val);
        else if (kind == JC_KIND_INTMAP) jc_imap_set_locked(m, skse_ctx_int(ctx, 1, 0), &val);
        else { SKSEFormRef fr = skse_formref_from_ptr(skse_ctx_form(ctx, 1)); jc_fmap_set_locked(m, &fr, &val); }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static void jc_map_hasKey_fn(PapyrusCtx *ctx, JCKind kind) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    size_t idx = (size_t)-1;
    if (m && m->kind == kind) {
        if (kind == JC_KIND_MAP) idx = jc_map_find_locked(m, skse_ctx_str(ctx, 1));
        else if (kind == JC_KIND_INTMAP) idx = jc_imap_find_locked(m, skse_ctx_int(ctx, 1, 0));
        else { SKSEFormRef fr = skse_formref_from_ptr(skse_ctx_form(ctx, 1)); idx = jc_fmap_find_locked(m, &fr); }
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_bool(ctx, idx != (size_t)-1);
}

static void jc_map_valueType_fn(PapyrusCtx *ctx, JCKind kind) {
    int32_t id = skse_ctx_int(ctx, 0, 0), vt = 0;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == kind) {
        size_t idx = (size_t)-1;
        if (kind == JC_KIND_MAP) idx = jc_map_find_locked(m, skse_ctx_str(ctx, 1));
        else if (kind == JC_KIND_INTMAP) idx = jc_imap_find_locked(m, skse_ctx_int(ctx, 1, 0));
        else { SKSEFormRef fr = skse_formref_from_ptr(skse_ctx_form(ctx, 1)); idx = jc_fmap_find_locked(m, &fr); }
        if (idx != (size_t)-1) vt = (int32_t)jc_obj_nth_val_locked(m, idx)->type;
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, vt);
}

static void jc_map_allKeys_fn(PapyrusCtx *ctx, JCKind kind) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    JCVal op_res = {0};
    int tmp = 0;
    int ok = (m && m->kind == kind) && jc_solve_eval_op_locked(m, "@keys", &op_res, &tmp);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, ok ? op_res.obj : 0);
}

static void jc_map_allValues_fn(PapyrusCtx *ctx, JCKind kind) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    JCVal op_res = {0};
    int tmp = 0;
    int ok = (m && m->kind == kind) && jc_solve_eval_op_locked(m, "@values", &op_res, &tmp);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, ok ? op_res.obj : 0);
}

static void fn_JM_allKeysPArray(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    size_t n = (m && m->kind == JC_KIND_MAP) ? m->u.map.len : 0u;
    if (n > 4096u) n = 4096u;
    char **keys = n ? (char **)malloc(n * sizeof(char *)) : NULL;
    for (size_t i = 0u; i < n && keys; i++) keys[i] = jc_strdup(m->u.map.items[i].key);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_str_arr(ctx, (const char *const *)keys, (uint32_t)n);
    for (size_t i = 0u; i < n && keys; i++) free(keys[i]);
    free(keys);
}
static void fn_JIM_allKeysPArray(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    size_t n = (m && m->kind == JC_KIND_INTMAP) ? m->u.imap.len : 0u;
    if (n > 4096u) n = 4096u;
    int32_t *keys = n ? (int32_t *)malloc(n * sizeof(int32_t)) : NULL;
    for (size_t i = 0u; i < n && keys; i++) keys[i] = m->u.imap.items[i].key;
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int_arr(ctx, keys, (uint32_t)n);
    free(keys);
}
static void fn_JFM_allKeysPArray(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    size_t n = (m && m->kind == JC_KIND_FORMMAP) ? m->u.fmap.len : 0u;
    if (n > 4096u) n = 4096u;
    SKSEFormRef *snap = n ? (SKSEFormRef *)malloc(n * sizeof(SKSEFormRef)) : NULL;
    for (size_t i = 0u; i < n && snap; i++) snap[i] = m->u.fmap.items[i].key;
    pthread_mutex_unlock(&g_jc_lock);
    uint32_t *forms = n ? (uint32_t *)malloc(n * sizeof(uint32_t)) : NULL;
    for (size_t i = 0u; i < n && forms && snap; i++) forms[i] = skse_formref_resolve_ptr(ctx->c, &snap[i]);
    skse_ctx_ret_form_arr(ctx, 0u, forms, (uint32_t)n);
    free(forms);
    free(snap);
}

static void jc_map_removeKey_fn(PapyrusCtx *ctx, JCKind kind) {
    int32_t id = skse_ctx_int(ctx, 0, 0), rm = 0;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == kind) {
        if (kind == JC_KIND_MAP) {
            size_t idx = jc_map_find_locked(m, skse_ctx_str(ctx, 1));
            if (idx != (size_t)-1) {
                free(m->u.map.items[idx].key);
                jc_val_clear_locked(&m->u.map.items[idx].val);
                if (idx + 1u < m->u.map.len) {
                    memmove(&m->u.map.items[idx], &m->u.map.items[idx + 1u],
                            (m->u.map.len - idx - 1u) * sizeof(JCMapEntry));
                }
                m->u.map.len--;
                rm = 1;
            }
        } else if (kind == JC_KIND_INTMAP) {
            size_t idx = jc_imap_find_locked(m, skse_ctx_int(ctx, 1, 0));
            if (idx != (size_t)-1) {
                jc_val_clear_locked(&m->u.imap.items[idx].val);
                if (idx + 1u < m->u.imap.len) {
                    memmove(&m->u.imap.items[idx], &m->u.imap.items[idx + 1u],
                            (m->u.imap.len - idx - 1u) * sizeof(JCIntMapEntry));
                }
                m->u.imap.len--;
                rm = 1;
            }
        } else {
            SKSEFormRef fr = skse_formref_from_ptr(skse_ctx_form(ctx, 1));
            size_t idx = jc_fmap_find_locked(m, &fr);
            if (idx != (size_t)-1) {
                jc_val_clear_locked(&m->u.fmap.items[idx].val);
                if (idx + 1u < m->u.fmap.len) {
                    memmove(&m->u.fmap.items[idx], &m->u.fmap.items[idx + 1u],
                            (m->u.fmap.len - idx - 1u) * sizeof(JCFormMapEntry));
                }
                m->u.fmap.len--;
                rm = 1;
            }
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_bool(ctx, rm);
}

static void fn_JC_addPairs(PapyrusCtx *ctx) {
    int32_t dst_id = skse_ctx_int(ctx, 0, 0), src_id = skse_ctx_int(ctx, 1, 0);
    int overwrite = skse_ctx_bool(ctx, 2, 1);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *dst = jc_get_obj(dst_id), *src = jc_get_obj(src_id);
    if (dst && src && dst->kind == src->kind) {
        if (src->kind == JC_KIND_MAP) {
            for (size_t i = 0u; i < src->u.map.len; i++) {
                if (!overwrite && jc_map_find_locked(dst, src->u.map.items[i].key) != (size_t)-1) continue;
                jc_map_set_locked(dst, src->u.map.items[i].key, &src->u.map.items[i].val);
            }
        } else if (src->kind == JC_KIND_INTMAP) {
            for (size_t i = 0u; i < src->u.imap.len; i++) {
                if (!overwrite && jc_imap_find_locked(dst, src->u.imap.items[i].key) != (size_t)-1) continue;
                jc_imap_set_locked(dst, src->u.imap.items[i].key, &src->u.imap.items[i].val);
            }
        } else if (src->kind == JC_KIND_FORMMAP) {
            for (size_t i = 0u; i < src->u.fmap.len; i++) {
                if (!overwrite && jc_fmap_find_locked(dst, &src->u.fmap.items[i].key) != (size_t)-1) continue;
                jc_fmap_set_locked(dst, &src->u.fmap.items[i].key, &src->u.fmap.items[i].val);
            }
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
}

static void fn_JM_nextKey(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    const char *prev = skse_ctx_str(ctx, 1), *endk = skse_ctx_str(ctx, 2);
    char *out = NULL;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == JC_KIND_MAP && m->u.map.len > 0u) {
        if (!prev || !prev[0] || strcasecmp(prev, endk) == 0) {
            out = jc_strdup(m->u.map.items[0].key);
        } else {
            size_t idx = jc_map_find_locked(m, prev);
            if (idx != (size_t)-1 && idx + 1u < m->u.map.len) out = jc_strdup(m->u.map.items[idx + 1u].key);
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_str(ctx, out ? out : endk);
    free(out);
}
static void fn_JM_getNthKey(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0), idx = skse_ctx_int(ctx, 1, 0);
    char *out = NULL;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == JC_KIND_MAP && idx >= 0 && (size_t)idx < m->u.map.len) {
        out = jc_strdup(m->u.map.items[idx].key);
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_str(ctx, out ? out : "");
    free(out);
}

static void fn_JIM_nextKey(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0), prev = skse_ctx_int(ctx, 1, 0), endk = skse_ctx_int(ctx, 2, 0);
    int32_t res = endk;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == JC_KIND_INTMAP && m->u.imap.len > 0u) {
        if (prev == endk) {
            res = m->u.imap.items[0].key;
        } else {
            size_t idx = jc_imap_find_locked(m, prev);
            if (idx != (size_t)-1 && idx + 1u < m->u.imap.len) res = m->u.imap.items[idx + 1u].key;
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, res);
}
static void fn_JIM_getNthKey(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0), idx = skse_ctx_int(ctx, 1, 0), res = 0;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == JC_KIND_INTMAP && idx >= 0 && (size_t)idx < m->u.imap.len) res = m->u.imap.items[idx].key;
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, res);
}

static void fn_JFM_nextKey(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0);
    SKSEFormRef prev = skse_formref_from_ptr(skse_ctx_form(ctx, 1));
    uint32_t end_ptr = skse_ctx_form(ctx, 2);
    SKSEFormRef endk = skse_formref_from_ptr(end_ptr);
    SKSEFormRef res = endk;
    int has = 0;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == JC_KIND_FORMMAP && m->u.fmap.len > 0u) {
        if (prev.form_id == 0u || skse_formref_equal(&prev, &endk)) {
            res = m->u.fmap.items[0].key; has = 1;
        } else {
            size_t idx = jc_fmap_find_locked(m, &prev);
            if (idx != (size_t)-1 && idx + 1u < m->u.fmap.len) { res = m->u.fmap.items[idx + 1u].key; has = 1; }
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_form(ctx, has ? skse_formref_resolve_ptr(ctx->c, &res) : end_ptr);
}
static void fn_JFM_getNthKey(PapyrusCtx *ctx) {
    int32_t id = skse_ctx_int(ctx, 0, 0), idx = skse_ctx_int(ctx, 1, 0);
    SKSEFormRef res = {0};
    int has = 0;
    pthread_mutex_lock(&g_jc_lock);
    JCObj *m = jc_get_obj(id);
    if (m && m->kind == JC_KIND_FORMMAP && idx >= 0 && (size_t)idx < m->u.fmap.len) {
        res = m->u.fmap.items[idx].key; has = 1;
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_form(ctx, has ? skse_formref_resolve_ptr(ctx->c, &res) : 0u);
}

#define DEFINE_MAP_WRAPPERS(Prefix, Kind) \
    static void fn_##Prefix##_getInt(PapyrusCtx *c)    { jc_map_get_fn(c, Kind, JC_VT_INT); } \
    static void fn_##Prefix##_getFlt(PapyrusCtx *c)    { jc_map_get_fn(c, Kind, JC_VT_FLOAT); } \
    static void fn_##Prefix##_getStr(PapyrusCtx *c)    { jc_map_get_fn(c, Kind, JC_VT_STRING); } \
    static void fn_##Prefix##_getObj(PapyrusCtx *c)    { jc_map_get_fn(c, Kind, JC_VT_OBJ); } \
    static void fn_##Prefix##_getForm(PapyrusCtx *c)   { jc_map_get_fn(c, Kind, JC_VT_FORM); } \
    static void fn_##Prefix##_setInt(PapyrusCtx *c)    { jc_map_set_fn(c, Kind, JC_VT_INT); } \
    static void fn_##Prefix##_setFlt(PapyrusCtx *c)    { jc_map_set_fn(c, Kind, JC_VT_FLOAT); } \
    static void fn_##Prefix##_setStr(PapyrusCtx *c)    { jc_map_set_fn(c, Kind, JC_VT_STRING); } \
    static void fn_##Prefix##_setObj(PapyrusCtx *c)    { jc_map_set_fn(c, Kind, JC_VT_OBJ); } \
    static void fn_##Prefix##_setForm(PapyrusCtx *c)   { jc_map_set_fn(c, Kind, JC_VT_FORM); } \
    static void fn_##Prefix##_hasKey(PapyrusCtx *c)    { jc_map_hasKey_fn(c, Kind); } \
    static void fn_##Prefix##_valueType(PapyrusCtx *c) { jc_map_valueType_fn(c, Kind); } \
    static void fn_##Prefix##_allKeys(PapyrusCtx *c)   { jc_map_allKeys_fn(c, Kind); } \
    static void fn_##Prefix##_allValues(PapyrusCtx *c) { jc_map_allValues_fn(c, Kind); } \
    static void fn_##Prefix##_removeKey(PapyrusCtx *c) { jc_map_removeKey_fn(c, Kind); }

DEFINE_MAP_WRAPPERS(JM,  JC_KIND_MAP)
DEFINE_MAP_WRAPPERS(JIM, JC_KIND_INTMAP)
DEFINE_MAP_WRAPPERS(JFM, JC_KIND_FORMMAP)

// ---- Class: JDB ---------------------------------------------------------------------------------

static void fn_JDB_root(PapyrusCtx *ctx) {
    pthread_mutex_lock(&g_jc_lock);
    int32_t r = jc_ensure_jdb_locked();
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, r);
}

static void jdb_solve_ret(PapyrusCtx *ctx, JCValType want) {
    JCVal snap;
    pthread_mutex_lock(&g_jc_lock);
    int32_t r = jc_ensure_jdb_locked();
    int ok = jc_solve_get_locked(r, skse_ctx_str(ctx, 0), &snap);
    pthread_mutex_unlock(&g_jc_lock);
    jc_ret_val_unlocked(ctx, want, &snap, ok, 1);
    jc_free_snap(&snap);
}
static void fn_JDB_solveInt(PapyrusCtx *c)  { jdb_solve_ret(c, JC_VT_INT); }
static void fn_JDB_solveFlt(PapyrusCtx *c)  { jdb_solve_ret(c, JC_VT_FLOAT); }
static void fn_JDB_solveStr(PapyrusCtx *c)  { jdb_solve_ret(c, JC_VT_STRING); }
static void fn_JDB_solveObj(PapyrusCtx *c)  { jdb_solve_ret(c, JC_VT_OBJ); }
static void fn_JDB_solveForm(PapyrusCtx *c) { jdb_solve_ret(c, JC_VT_FORM); }

static void jdb_solve_set(PapyrusCtx *ctx, JCValType vt) {
    JCVal v = jc_ctx_arg_val(ctx, vt, 1);
    int cm = skse_ctx_bool(ctx, 2, 0);
    pthread_mutex_lock(&g_jc_lock);
    int32_t r = jc_ensure_jdb_locked();
    int ok = jc_solve_set_locked(r, skse_ctx_str(ctx, 0), &v, cm);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_bool(ctx, ok);
}
static void fn_JDB_solveIntSetter(PapyrusCtx *c)  { jdb_solve_set(c, JC_VT_INT); }
static void fn_JDB_solveFltSetter(PapyrusCtx *c)  { jdb_solve_set(c, JC_VT_FLOAT); }
static void fn_JDB_solveStrSetter(PapyrusCtx *c)  { jdb_solve_set(c, JC_VT_STRING); }
static void fn_JDB_solveObjSetter(PapyrusCtx *c)  { jdb_solve_set(c, JC_VT_OBJ); }
static void fn_JDB_solveFormSetter(PapyrusCtx *c) { jdb_solve_set(c, JC_VT_FORM); }

static void fn_JDB_setObj(PapyrusCtx *ctx) {
    JCVal v = jc_ctx_arg_val(ctx, JC_VT_OBJ, 1);
    pthread_mutex_lock(&g_jc_lock);
    JCObj *r = jc_get_obj(jc_ensure_jdb_locked());
    if (r) jc_map_set_locked(r, skse_ctx_str(ctx, 0), &v);
    pthread_mutex_unlock(&g_jc_lock);
}
static void fn_JDB_hasPath(PapyrusCtx *ctx) {
    JCVal snap;
    pthread_mutex_lock(&g_jc_lock);
    int ok = jc_solve_get_locked(jc_ensure_jdb_locked(), skse_ctx_str(ctx, 0), &snap);
    pthread_mutex_unlock(&g_jc_lock);
    jc_free_snap(&snap);
    skse_ctx_ret_bool(ctx, ok);
}
static void fn_JDB_allKeys(PapyrusCtx *ctx) {
    pthread_mutex_lock(&g_jc_lock);
    JCObj *r = jc_get_obj(jc_ensure_jdb_locked());
    JCVal op_res = {0}; int tmp = 0;
    int ok = r && jc_solve_eval_op_locked(r, "@keys", &op_res, &tmp);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, ok ? op_res.obj : 0);
}
static void fn_JDB_allValues(PapyrusCtx *ctx) {
    pthread_mutex_lock(&g_jc_lock);
    JCObj *r = jc_get_obj(jc_ensure_jdb_locked());
    JCVal op_res = {0}; int tmp = 0;
    int ok = r && jc_solve_eval_op_locked(r, "@values", &op_res, &tmp);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, ok ? op_res.obj : 0);
}
static void fn_JDB_writeToFile(PapyrusCtx *ctx) {
    char p[1400];
    if (!jc_resolve_path(skse_ctx_str(ctx, 0), 1, p, sizeof(p))) return;
    pthread_mutex_lock(&g_jc_lock);
    int32_t r = jc_ensure_jdb_locked();
    size_t vis_n = g_jc_cap + 1u;
    uint8_t *vis = (uint8_t *)calloc(vis_n, 1u);
    SKSEJson *j = vis ? jc_obj_to_json_locked(r, vis, vis_n) : NULL;
    free(vis);
    pthread_mutex_unlock(&g_jc_lock);
    if (j) { skse_json_save_file(p, j, 1); skse_json_free(j); }
}

// ---- Class: JFormDB -----------------------------------------------------------------------------

static int32_t jfmdb_make_entries_locked(const char *storage) {
    if (!storage || !storage[0]) return 0;
    JCObj *root = jc_get_obj(jc_ensure_jdb_locked());
    if (!root) return 0;
    size_t idx = jc_map_find_locked(root, storage);
    if (idx != (size_t)-1 && root->u.map.items[idx].val.type == JC_VT_OBJ) {
        JCObj *fm = jc_get_obj(root->u.map.items[idx].val.obj);
        if (fm && fm->kind == JC_KIND_FORMMAP) return fm->id;
    }
    int32_t fm_id = jc_alloc_locked(JC_KIND_FORMMAP, 0);
    if (fm_id > 0) {
        JCVal v = { .type = JC_VT_OBJ, .obj = fm_id };
        jc_map_set_locked(jc_get_obj(g_jc_jdb_root), storage, &v);
    }
    return fm_id;
}

static int32_t jfmdb_find_entry_locked(const char *storage, const SKSEFormRef *fkey, int create) {
    int32_t fm_id = create ? jfmdb_make_entries_locked(storage) : 0;
    if (!create) {
        JCObj *root = jc_get_obj(jc_ensure_jdb_locked());
        size_t idx = root ? jc_map_find_locked(root, storage) : (size_t)-1;
        if (idx != (size_t)-1 && root->u.map.items[idx].val.type == JC_VT_OBJ) {
            fm_id = root->u.map.items[idx].val.obj;
        }
    }
    JCObj *fm = jc_get_obj(fm_id);
    if (!fm || fm->kind != JC_KIND_FORMMAP || !fkey || !fkey->form_id) return 0;
    size_t eidx = jc_fmap_find_locked(fm, fkey);
    if (eidx != (size_t)-1 && fm->u.fmap.items[eidx].val.type == JC_VT_OBJ) {
        return fm->u.fmap.items[eidx].val.obj;
    }
    if (!create) return 0;
    int32_t entry_id = jc_alloc_locked(JC_KIND_MAP, 0);
    if (entry_id > 0) {
        JCVal ev = { .type = JC_VT_OBJ, .obj = entry_id };
        jc_fmap_set_locked(jc_get_obj(fm_id), fkey, &ev);
    }
    return entry_id;
}

// Split ".storageName.rest.of.path" into storageName + ".rest.of.path"
static int jfmdb_split_path(const char *path, char *storage, size_t stor_sz, const char **rest) {
    if (!path) return 0;
    const char *p = path;
    while (*p == '.') p++;
    if (!*p) return 0;
    const char *dot = strchr(p, '.');
    const char *br = strchr(p, '[');
    const char *end = p + strlen(p);
    if (dot && dot < end) end = dot;
    if (br && br < end) end = br;
    size_t len = (size_t)(end - p);
    if (len == 0u || len >= stor_sz) return 0;
    memcpy(storage, p, len);
    storage[len] = '\0';
    *rest = end;
    return 1;
}

static void fn_JFDB_setEntry(PapyrusCtx *ctx) {
    const char *storage = skse_ctx_str(ctx, 0);
    SKSEFormRef fkey = skse_formref_from_ptr(skse_ctx_form(ctx, 1));
    int32_t eid = skse_ctx_int(ctx, 2, 0);
    if (!fkey.form_id) return;
    pthread_mutex_lock(&g_jc_lock);
    int32_t fm_id = jfmdb_make_entries_locked(storage);
    JCObj *fm = jc_get_obj(fm_id);
    if (fm) {
        JCVal v = { .type = JC_VT_OBJ, .obj = eid };
        jc_fmap_set_locked(fm, &fkey, &v);
    }
    pthread_mutex_unlock(&g_jc_lock);
}
static void fn_JFDB_makeEntries(PapyrusCtx *ctx) {
    pthread_mutex_lock(&g_jc_lock);
    int32_t fm_id = jfmdb_make_entries_locked(skse_ctx_str(ctx, 0));
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, fm_id);
}
static void fn_JFDB_findEntry(PapyrusCtx *ctx) {
    const char *storage = skse_ctx_str(ctx, 0);
    SKSEFormRef fkey = skse_formref_from_ptr(skse_ctx_form(ctx, 1));
    pthread_mutex_lock(&g_jc_lock);
    int32_t eid = jfmdb_find_entry_locked(storage, &fkey, 0);
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, eid);
}

static void jfdb_solve_ret(PapyrusCtx *ctx, JCValType want, int has_def) {
    SKSEFormRef fkey = skse_formref_from_ptr(skse_ctx_form(ctx, 0));
    const char *path = skse_ctx_str(ctx, 1), *rest = "";
    char stor[128];
    JCVal snap = {0};
    int ok = 0;
    if (jfmdb_split_path(path, stor, sizeof(stor), &rest)) {
        pthread_mutex_lock(&g_jc_lock);
        int32_t eid = jfmdb_find_entry_locked(stor, &fkey, 0);
        if (eid > 0) ok = jc_solve_get_locked(eid, rest, &snap);
        pthread_mutex_unlock(&g_jc_lock);
    }
    jc_ret_val_unlocked(ctx, want, &snap, ok, has_def ? 2 : -1);
    jc_free_snap(&snap);
}
static void fn_JFDB_solveInt(PapyrusCtx *c)  { jfdb_solve_ret(c, JC_VT_INT, 1); }
static void fn_JFDB_solveFlt(PapyrusCtx *c)  { jfdb_solve_ret(c, JC_VT_FLOAT, 1); }
static void fn_JFDB_solveStr(PapyrusCtx *c)  { jfdb_solve_ret(c, JC_VT_STRING, 1); }
static void fn_JFDB_solveObj(PapyrusCtx *c)  { jfdb_solve_ret(c, JC_VT_OBJ, 1); }
static void fn_JFDB_solveForm(PapyrusCtx *c) { jfdb_solve_ret(c, JC_VT_FORM, 1); }
static void fn_JFDB_getInt(PapyrusCtx *c)    { jfdb_solve_ret(c, JC_VT_INT, 0); }
static void fn_JFDB_getFlt(PapyrusCtx *c)    { jfdb_solve_ret(c, JC_VT_FLOAT, 0); }
static void fn_JFDB_getStr(PapyrusCtx *c)    { jfdb_solve_ret(c, JC_VT_STRING, 0); }
static void fn_JFDB_getObj(PapyrusCtx *c)    { jfdb_solve_ret(c, JC_VT_OBJ, 0); }
static void fn_JFDB_getForm(PapyrusCtx *c)   { jfdb_solve_ret(c, JC_VT_FORM, 0); }

static void jfdb_solve_set(PapyrusCtx *ctx, JCValType vt, int force_create, int has_ret) {
    SKSEFormRef fkey = skse_formref_from_ptr(skse_ctx_form(ctx, 0));
    const char *path = skse_ctx_str(ctx, 1), *rest = "";
    JCVal val = jc_ctx_arg_val(ctx, vt, 2);
    int cm = force_create ? 1 : skse_ctx_bool(ctx, 3, 0);
    char stor[128];
    int ok = 0;
    if (fkey.form_id && jfmdb_split_path(path, stor, sizeof(stor), &rest)) {
        pthread_mutex_lock(&g_jc_lock);
        int32_t eid = jfmdb_find_entry_locked(stor, &fkey, cm);
        if (eid > 0 && rest[0]) ok = jc_solve_set_locked(eid, rest, &val, cm);
        pthread_mutex_unlock(&g_jc_lock);
    }
    if (has_ret) skse_ctx_ret_bool(ctx, ok);
}
static void fn_JFDB_solveIntSetter(PapyrusCtx *c)  { jfdb_solve_set(c, JC_VT_INT, 0, 1); }
static void fn_JFDB_solveFltSetter(PapyrusCtx *c)  { jfdb_solve_set(c, JC_VT_FLOAT, 0, 1); }
static void fn_JFDB_solveStrSetter(PapyrusCtx *c)  { jfdb_solve_set(c, JC_VT_STRING, 0, 1); }
static void fn_JFDB_solveObjSetter(PapyrusCtx *c)  { jfdb_solve_set(c, JC_VT_OBJ, 0, 1); }
static void fn_JFDB_solveFormSetter(PapyrusCtx *c) { jfdb_solve_set(c, JC_VT_FORM, 0, 1); }
static void fn_JFDB_setInt(PapyrusCtx *c)          { jfdb_solve_set(c, JC_VT_INT, 1, 0); }
static void fn_JFDB_setFlt(PapyrusCtx *c)          { jfdb_solve_set(c, JC_VT_FLOAT, 1, 0); }
static void fn_JFDB_setStr(PapyrusCtx *c)          { jfdb_solve_set(c, JC_VT_STRING, 1, 0); }
static void fn_JFDB_setObj(PapyrusCtx *c)          { jfdb_solve_set(c, JC_VT_OBJ, 1, 0); }
static void fn_JFDB_setForm(PapyrusCtx *c)         { jfdb_solve_set(c, JC_VT_FORM, 1, 0); }

static void fn_JFDB_hasPath(PapyrusCtx *ctx) {
    SKSEFormRef fkey = skse_formref_from_ptr(skse_ctx_form(ctx, 0));
    const char *path = skse_ctx_str(ctx, 1), *rest = "";
    char stor[128];
    int ok = 0;
    if (jfmdb_split_path(path, stor, sizeof(stor), &rest)) {
        JCVal snap;
        pthread_mutex_lock(&g_jc_lock);
        int32_t eid = jfmdb_find_entry_locked(stor, &fkey, 0);
        if (eid > 0) ok = jc_solve_get_locked(eid, rest, &snap);
        pthread_mutex_unlock(&g_jc_lock);
        jc_free_snap(&snap);
    }
    skse_ctx_ret_bool(ctx, ok);
}

static void jfdb_all_kv(PapyrusCtx *ctx, const char *op) {
    SKSEFormRef fkey = skse_formref_from_ptr(skse_ctx_form(ctx, 0));
    const char *path = skse_ctx_str(ctx, 1), *rest = "";
    char stor[128];
    int32_t out_id = 0;
    if (jfmdb_split_path(path, stor, sizeof(stor), &rest)) {
        pthread_mutex_lock(&g_jc_lock);
        int32_t eid = jfmdb_find_entry_locked(stor, &fkey, 0);
        JCObj *target = jc_get_obj(eid);
        if (target && rest[0] && !(rest[0] == '.' && rest[1] == '\0')) {
            JCVal snap;
            target = (jc_solve_get_locked(eid, rest, &snap) && snap.type == JC_VT_OBJ)
                   ? jc_get_obj(snap.obj) : NULL;
            jc_free_snap(&snap);
        }
        if (target) {
            JCVal op_res = {0}; int tmp = 0;
            if (jc_solve_eval_op_locked(target, op, &op_res, &tmp)) out_id = op_res.obj;
        }
        pthread_mutex_unlock(&g_jc_lock);
    }
    skse_ctx_ret_int(ctx, out_id);
}
static void fn_JFDB_allKeys(PapyrusCtx *c)   { jfdb_all_kv(c, "@keys"); }
static void fn_JFDB_allValues(PapyrusCtx *c) { jfdb_all_kv(c, "@values"); }

// ---- Class: JString -----------------------------------------------------------------------------

static void fn_JS_wrap(PapyrusCtx *ctx) {
    const char *src = skse_ctx_str(ctx, 0);
    int32_t width = skse_ctx_int(ctx, 1, 60);
    if (width <= 0) width = 60;
    pthread_mutex_lock(&g_jc_lock);
    int32_t aid = jc_alloc_locked(JC_KIND_ARRAY, 0);
    JCObj *a = jc_get_obj(aid);
    if (a && src) {
        size_t len = strlen(src), pos = 0u;
        while (pos < len) {
            size_t take = (len - pos <= (size_t)width) ? (len - pos) : (size_t)width;
            if (pos + take < len) {
                size_t sp = take;
                while (sp > 0u && !isspace((unsigned char)src[pos + sp])) sp--;
                if (sp > 0u) take = sp;
            }
            char *line = (char *)malloc(take + 1u);
            if (!line) break;
            memcpy(line, src + pos, take);
            line[take] = '\0';
            JCVal kv = { .type = JC_VT_STRING, .s = line };
            jc_arr_push_locked(a, &kv, -1);
            free(line);
            pos += take;
            while (pos < len && isspace((unsigned char)src[pos])) pos++;
        }
    }
    pthread_mutex_unlock(&g_jc_lock);
    skse_ctx_ret_int(ctx, aid);
}

static void fn_JS_encodeFormToString(PapyrusCtx *ctx) {
    SKSEFormRef r = skse_formref_from_ptr(skse_ctx_form(ctx, 0));
    char buf[320];
    skse_formref_encode_jc(&r, buf, sizeof(buf));
    skse_ctx_ret_str(ctx, buf);
}

static void fn_JS_decodeFormStringToForm(PapyrusCtx *ctx) {
    SKSEFormRef r;
    uint32_t f = skse_formref_decode_jc(skse_ctx_str(ctx, 0), &r)
               ? skse_formref_resolve_ptr(ctx->c, &r) : 0u;
    skse_ctx_ret_form(ctx, f);
}

static void fn_JS_generateUUID(PapyrusCtx *ctx) {
    static uint32_t seq = 1u;
    uint8_t b[16];
    uint32_t s = __atomic_fetch_add(&seq, 1u, __ATOMIC_RELAXED);
    for (int i = 0; i < 16; i++) b[i] = (uint8_t)(arc4random() & 0xFFu);
    b[0] ^= (uint8_t)(s & 0xFFu);
    b[6] = (uint8_t)((b[6] & 0x0Fu) | 0x40u);
    b[8] = (uint8_t)((b[8] & 0x3Fu) | 0x80u);
    char uuid[48];
    snprintf(uuid, sizeof(uuid),
             "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
             b[0],b[1],b[2],b[3], b[4],b[5], b[6],b[7], b[8],b[9], b[10],b[11],b[12],b[13],b[14],b[15]);
    skse_ctx_ret_str(ctx, uuid);
}

// ---- Cosave Export / Import ---------------------------------------------------------------------

static SKSEJson *jc_cosave_encode_val(const JCVal *v) {
    SKSEJson *row = skse_json_object();
    if (!row) return NULL;
    skse_json_obj_set(row, "t", skse_json_int((int64_t)v->type), 0);
    switch (v->type) {
    case JC_VT_INT:    skse_json_obj_set(row, "v", skse_json_int(v->i), 0); break;
    case JC_VT_FLOAT:  skse_json_obj_set(row, "v", skse_json_float((double)v->f), 0); break;
    case JC_VT_STRING: skse_json_obj_set(row, "v", skse_json_str(v->s), 0); break;
    case JC_VT_OBJ:    skse_json_obj_set(row, "v", skse_json_int(v->obj), 0); break;
    case JC_VT_FORM: {
        char buf[320];
        skse_formref_encode_jc(&v->form, buf, sizeof(buf));
        skse_json_obj_set(row, "v", skse_json_str(buf), 0);
        break;
    }
    default: break;
    }
    return row;
}

static JCVal jc_cosave_decode_val(const SKSEJson *row) {
    JCVal v;
    memset(&v, 0, sizeof(v));
    if (!row || skse_json_type(row) != SKSE_JSON_OBJECT) return v;
    int t = (int)skse_json_as_int(skse_json_obj_get(row, "t", 0), 0);
    SKSEJson *jv = skse_json_obj_get(row, "v", 0);
    v.type = (JCValType)t;
    if (t == JC_VT_INT)         v.i = (int32_t)skse_json_as_int(jv, 0);
    else if (t == JC_VT_FLOAT)  v.f = (float)skse_json_as_float(jv, 0.0);
    else if (t == JC_VT_STRING) v.s = (char *)skse_json_as_str(jv, "");
    else if (t == JC_VT_OBJ)    v.obj = (int32_t)skse_json_as_int(jv, 0);
    else if (t == JC_VT_FORM)   skse_formref_decode_jc(skse_json_as_str(jv, ""), &v.form);
    else                        v.type = JC_VT_NONE;
    return v;
}

static void jc_mark_reachable_locked(int32_t id, uint8_t *keep, size_t keep_n) {
    if (id <= 0 || (size_t)id >= keep_n || keep[id]) return;
    JCObj *o = jc_get_obj(id);
    if (!o) return;
    keep[id] = 1u;
    size_t n = jc_obj_len_locked(o);
    for (size_t i = 0u; i < n; i++) {
        const JCVal *v = jc_obj_nth_val_locked(o, i);
        if (v && v->type == JC_VT_OBJ && v->obj > 0) jc_mark_reachable_locked(v->obj, keep, keep_n);
    }
}

SKSEJson *skse_jcontainers_export_json(void) {
    pthread_mutex_lock(&g_jc_lock);
    SKSEJson *root = skse_json_object();
    if (!root) { pthread_mutex_unlock(&g_jc_lock); return NULL; }
    skse_json_obj_set(root, "jdbRoot", skse_json_int(g_jc_jdb_root), 0);

    size_t keep_n = g_jc_cap + 1u;
    uint8_t *keep = (uint8_t *)calloc(keep_n, 1u);
    if (keep) {
        if (g_jc_jdb_root > 0) jc_mark_reachable_locked(g_jc_jdb_root, keep, keep_n);
        for (size_t i = 0u; i < g_jc_cap; i++) {
            JCObj *o = &g_jc_objs[i];
            if (o->kind != JC_KIND_FREE && o->refcount > 0) {
                jc_mark_reachable_locked(o->id, keep, keep_n);
            }
        }
    }

    SKSEJson *objs = skse_json_array();
    char buf[320];
    for (size_t i = 0u; i < g_jc_cap && keep && objs; i++) {
        JCObj *o = &g_jc_objs[i];
        if (o->kind == JC_KIND_FREE || !keep[o->id]) continue;
        SKSEJson *jo = skse_json_object();
        skse_json_obj_set(jo, "id", skse_json_int(o->id), 0);
        skse_json_obj_set(jo, "kind", skse_json_int((int64_t)o->kind), 0);
        skse_json_obj_set(jo, "rc", skse_json_int(o->refcount), 0);
        skse_json_obj_set(jo, "er", skse_json_int(o->ever_retained), 0);
        skse_json_obj_set(jo, "pin", skse_json_int(o->pinned), 0);
        if (o->tag)  skse_json_obj_set(jo, "tag", skse_json_str(o->tag), 0);
        if (o->pool) skse_json_obj_set(jo, "pool", skse_json_str(o->pool), 0);

        SKSEJson *entries = skse_json_array();
        if (o->kind == JC_KIND_ARRAY) {
            for (size_t j = 0u; j < o->u.arr.len; j++) {
                skse_json_arr_push(entries, jc_cosave_encode_val(&o->u.arr.items[j]));
            }
        } else if (o->kind == JC_KIND_MAP) {
            for (size_t j = 0u; j < o->u.map.len; j++) {
                SKSEJson *kv = skse_json_object();
                skse_json_obj_set(kv, "k", skse_json_str(o->u.map.items[j].key), 0);
                skse_json_obj_set(kv, "v", jc_cosave_encode_val(&o->u.map.items[j].val), 0);
                skse_json_arr_push(entries, kv);
            }
        } else if (o->kind == JC_KIND_INTMAP) {
            for (size_t j = 0u; j < o->u.imap.len; j++) {
                SKSEJson *kv = skse_json_object();
                skse_json_obj_set(kv, "k", skse_json_int(o->u.imap.items[j].key), 0);
                skse_json_obj_set(kv, "v", jc_cosave_encode_val(&o->u.imap.items[j].val), 0);
                skse_json_arr_push(entries, kv);
            }
        } else if (o->kind == JC_KIND_FORMMAP) {
            for (size_t j = 0u; j < o->u.fmap.len; j++) {
                SKSEJson *kv = skse_json_object();
                skse_formref_encode_jc(&o->u.fmap.items[j].key, buf, sizeof(buf));
                skse_json_obj_set(kv, "k", skse_json_str(buf), 0);
                skse_json_obj_set(kv, "v", jc_cosave_encode_val(&o->u.fmap.items[j].val), 0);
                skse_json_arr_push(entries, kv);
            }
        }
        skse_json_obj_set(jo, "entries", entries, 0);
        skse_json_arr_push(objs, jo);
    }
    free(keep);
    skse_json_obj_set(root, "objects", objs, 0);
    pthread_mutex_unlock(&g_jc_lock);
    return root;
}

void skse_jcontainers_import_json(const SKSEJson *root) {
    if (!root || skse_json_type(root) != SKSE_JSON_OBJECT) return;
    skse_plugin_jcontainers_reset();

    pthread_mutex_lock(&g_jc_lock);
    g_jc_jdb_root = (int32_t)skse_json_as_int(skse_json_obj_get(root, "jdbRoot", 0), 0);
    SKSEJson *objs = skse_json_obj_get(root, "objects", 0);
    size_t n = skse_json_arr_len(objs);
    // Pass 1: allocate all handle IDs first so forward OBJ references remain valid.
    for (size_t i = 0u; i < n; i++) {
        SKSEJson *jo = skse_json_arr_get(objs, i);
        int32_t id = (int32_t)skse_json_as_int(skse_json_obj_get(jo, "id", 0), 0);
        JCKind kind = (JCKind)skse_json_as_int(skse_json_obj_get(jo, "kind", 0), 0);
        if (id > 0 && kind >= JC_KIND_ARRAY && kind <= JC_KIND_FORMMAP) {
            int32_t got = jc_alloc_locked(kind, id);
            JCObj *o = jc_get_obj(got);
            if (o) {
                o->ever_retained = (uint8_t)skse_json_as_int(skse_json_obj_get(jo, "er", 0), 0);
                o->pinned = (uint8_t)skse_json_as_int(skse_json_obj_get(jo, "pin", 0), 0);
                const char *tag = skse_json_as_str(skse_json_obj_get(jo, "tag", 0), NULL);
                const char *pool = skse_json_as_str(skse_json_obj_get(jo, "pool", 0), NULL);
                if (tag) o->tag = jc_strdup(tag);
                if (pool) o->pool = jc_strdup(pool);
            }
        }
    }
    // Pass 2: populate entries and restore exact saved refcounts.
    for (size_t i = 0u; i < n; i++) {
        SKSEJson *jo = skse_json_arr_get(objs, i);
        int32_t id = (int32_t)skse_json_as_int(skse_json_obj_get(jo, "id", 0), 0);
        JCObj *o = jc_get_obj(id);
        SKSEJson *entries = skse_json_obj_get(jo, "entries", 0);
        if (!o || !entries) continue;
        size_t en = skse_json_arr_len(entries);
        for (size_t j = 0u; j < en; j++) {
            SKSEJson *ent = skse_json_arr_get(entries, j);
            if (o->kind == JC_KIND_ARRAY) {
                JCVal v = jc_cosave_decode_val(ent);
                jc_arr_push_locked(o, &v, -1);
            } else {
                JCVal v = jc_cosave_decode_val(skse_json_obj_get(ent, "v", 0));
                SKSEJson *jk = skse_json_obj_get(ent, "k", 0);
                if (o->kind == JC_KIND_MAP) jc_map_set_locked(o, skse_json_as_str(jk, ""), &v);
                else if (o->kind == JC_KIND_INTMAP) jc_imap_set_locked(o, (int32_t)skse_json_as_int(jk, 0), &v);
                else {
                    SKSEFormRef kf = {0};
                    skse_formref_decode_jc(skse_json_as_str(jk, ""), &kf);
                    jc_fmap_set_locked(o, &kf, &v);
                }
            }
        }
    }
    for (size_t i = 0u; i < n; i++) {
        SKSEJson *jo = skse_json_arr_get(objs, i);
        int32_t id = (int32_t)skse_json_as_int(skse_json_obj_get(jo, "id", 0), 0);
        JCObj *o = jc_get_obj(id);
        if (o) o->refcount = (int32_t)skse_json_as_int(skse_json_obj_get(jo, "rc", 0), 0);
    }
    pthread_mutex_unlock(&g_jc_lock);
}

// ---- Registration -------------------------------------------------------------------------------

static void reg_map_class(CPU *c, uint32_t reg, const char *cls, uint32_t kt, uint32_t kat,
                          SKSEPapyrusFn fn_obj,
                          SKSEPapyrusFn gi, SKSEPapyrusFn gf, SKSEPapyrusFn gs, SKSEPapyrusFn go, SKSEPapyrusFn gF,
                          SKSEPapyrusFn si, SKSEPapyrusFn sf, SKSEPapyrusFn ss, SKSEPapyrusFn so, SKSEPapyrusFn sF,
                          SKSEPapyrusFn has, SKSEPapyrusFn vt, SKSEPapyrusFn ak, SKSEPapyrusFn akp, SKSEPapyrusFn av,
                          SKSEPapyrusFn rk, SKSEPapyrusFn nk, SKSEPapyrusFn gnk) {
    uint32_t a_i[]    = { SKSE_VM_INT };
    uint32_t a_ib[]   = { SKSE_VM_INT, SKSE_VM_BOOL };
    uint32_t a_ii[]   = { SKSE_VM_INT, SKSE_VM_INT };
    uint32_t a_iib[]  = { SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_BOOL };
    uint32_t a_ik[]   = { SKSE_VM_INT, kt };
    uint32_t a_ik_i[] = { SKSE_VM_INT, kt, SKSE_VM_INT };
    uint32_t a_ik_f[] = { SKSE_VM_INT, kt, SKSE_VM_FLOAT };
    uint32_t a_ik_s[] = { SKSE_VM_INT, kt, SKSE_VM_STRING };
    uint32_t a_ik_F[] = { SKSE_VM_INT, kt, SKSE_TYPE_FORM_MARKER };
    uint32_t a_ikk[]  = { SKSE_VM_INT, kt, kt };

    skse_reg_papyrus_fn(c, reg, cls, "object",        1, SKSE_VM_INT,           0, NULL,   fn_obj);
    skse_reg_papyrus_fn(c, reg, cls, "getInt",        1, SKSE_VM_INT,           3, a_ik_i, gi);
    skse_reg_papyrus_fn(c, reg, cls, "getFlt",        1, SKSE_VM_FLOAT,         3, a_ik_f, gf);
    skse_reg_papyrus_fn(c, reg, cls, "getStr",        1, SKSE_VM_STRING,        3, a_ik_s, gs);
    skse_reg_papyrus_fn(c, reg, cls, "getObj",        1, SKSE_VM_INT,           3, a_ik_i, go);
    skse_reg_papyrus_fn(c, reg, cls, "getForm",       1, SKSE_TYPE_FORM_MARKER, 3, a_ik_F, gF);
    skse_reg_papyrus_fn(c, reg, cls, "setInt",        1, SKSE_VM_NONE,          3, a_ik_i, si);
    skse_reg_papyrus_fn(c, reg, cls, "setFlt",        1, SKSE_VM_NONE,          3, a_ik_f, sf);
    skse_reg_papyrus_fn(c, reg, cls, "setStr",        1, SKSE_VM_NONE,          3, a_ik_s, ss);
    skse_reg_papyrus_fn(c, reg, cls, "setObj",        1, SKSE_VM_NONE,          3, a_ik_i, so);
    skse_reg_papyrus_fn(c, reg, cls, "setForm",       1, SKSE_VM_NONE,          3, a_ik_F, sF);
    skse_reg_papyrus_fn(c, reg, cls, "hasKey",        1, SKSE_VM_BOOL,          2, a_ik,   has);
    skse_reg_papyrus_fn(c, reg, cls, "valueType",     1, SKSE_VM_INT,           2, a_ik,   vt);
    skse_reg_papyrus_fn(c, reg, cls, "allKeys",       1, SKSE_VM_INT,           1, a_i,    ak);
    skse_reg_papyrus_fn(c, reg, cls, "allKeysPArray", 1, kat,                   1, a_i,    akp);
    skse_reg_papyrus_fn(c, reg, cls, "allValues",     1, SKSE_VM_INT,           1, a_i,    av);
    skse_reg_papyrus_fn(c, reg, cls, "removeKey",     1, SKSE_VM_BOOL,          2, a_ik,   rk);
    skse_reg_papyrus_fn(c, reg, cls, "count",         1, SKSE_VM_INT,           1, a_i,    fn_JV_count);
    skse_reg_papyrus_fn(c, reg, cls, "clear",         1, SKSE_VM_NONE,          1, a_i,    fn_JV_clear);
    skse_reg_papyrus_fn(c, reg, cls, "addPairs",      1, SKSE_VM_NONE,          3, a_iib,  fn_JC_addPairs);
    skse_reg_papyrus_fn(c, reg, cls, "nextKey",       1, kt,                    3, a_ikk,  nk);
    skse_reg_papyrus_fn(c, reg, cls, "getNthKey",     1, kt,                    2, a_ii,   gnk);
    (void)a_ib;
}

void skse_register_plugin_jcontainers(CPU *c, uint32_t reg) {
    static const uint32_t a_s[]     = { SKSE_VM_STRING };
    static const uint32_t a_ss[]    = { SKSE_VM_STRING, SKSE_VM_STRING };
    static const uint32_t a_si[]    = { SKSE_VM_STRING, SKSE_VM_INT };
    static const uint32_t a_sf[]    = { SKSE_VM_STRING, SKSE_VM_FLOAT };
    static const uint32_t a_sF[]    = { SKSE_VM_STRING, SKSE_TYPE_FORM_MARKER };
    static const uint32_t a_sib[]   = { SKSE_VM_STRING, SKSE_VM_INT, SKSE_VM_BOOL };
    static const uint32_t a_sfb[]   = { SKSE_VM_STRING, SKSE_VM_FLOAT, SKSE_VM_BOOL };
    static const uint32_t a_ssb[]   = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_BOOL };
    static const uint32_t a_sFb[]   = { SKSE_VM_STRING, SKSE_TYPE_FORM_MARKER, SKSE_VM_BOOL };
    static const uint32_t a_i[]     = { SKSE_VM_INT };
    static const uint32_t a_b[]     = { SKSE_VM_BOOL };
    static const uint32_t a_is[]    = { SKSE_VM_INT, SKSE_VM_STRING };
    static const uint32_t a_ii[]    = { SKSE_VM_INT, SKSE_VM_INT };
    static const uint32_t a_iii[]   = { SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_INT };
    static const uint32_t a_iif[]   = { SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_FLOAT };
    static const uint32_t a_iis[]   = { SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_STRING };
    static const uint32_t a_iiF[]   = { SKSE_VM_INT, SKSE_VM_INT, SKSE_TYPE_FORM_MARKER };
    static const uint32_t a_ifi[]   = { SKSE_VM_INT, SKSE_VM_FLOAT, SKSE_VM_INT };
    static const uint32_t a_isi[]   = { SKSE_VM_INT, SKSE_VM_STRING, SKSE_VM_INT };
    static const uint32_t a_iFi[]   = { SKSE_VM_INT, SKSE_TYPE_FORM_MARKER, SKSE_VM_INT };
    static const uint32_t a_isf[]   = { SKSE_VM_INT, SKSE_VM_STRING, SKSE_VM_FLOAT };
    static const uint32_t a_iss[]   = { SKSE_VM_INT, SKSE_VM_STRING, SKSE_VM_STRING };
    static const uint32_t a_isF[]   = { SKSE_VM_INT, SKSE_VM_STRING, SKSE_TYPE_FORM_MARKER };
    static const uint32_t a_isib[]  = { SKSE_VM_INT, SKSE_VM_STRING, SKSE_VM_INT, SKSE_VM_BOOL };
    static const uint32_t a_isfb[]  = { SKSE_VM_INT, SKSE_VM_STRING, SKSE_VM_FLOAT, SKSE_VM_BOOL };
    static const uint32_t a_issb[]  = { SKSE_VM_INT, SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_BOOL };
    static const uint32_t a_isFb[]  = { SKSE_VM_INT, SKSE_VM_STRING, SKSE_TYPE_FORM_MARKER, SKSE_VM_BOOL };
    static const uint32_t a_ia[]    = { SKSE_VM_INT_ARR };
    static const uint32_t a_fa[]    = { SKSE_VM_FLOAT_ARR };
    static const uint32_t a_sa[]    = { SKSE_VM_STRING_ARR };
    static const uint32_t a_ba[]    = { SKSE_VM_BOOL_ARR };
    static const uint32_t a_Fa[]    = { SKSE_TYPE_FORM_ARR_MARKER };
    static const uint32_t a_iFLi[]  = { SKSE_VM_INT, SKSE_TYPE_TYPED_MARKER(0x5Bu), SKSE_VM_INT };
    static const uint32_t a_wp_i[]  = { SKSE_VM_INT, SKSE_VM_INT_ARR, SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_INT };
    static const uint32_t a_wp_f[]  = { SKSE_VM_INT, SKSE_VM_FLOAT_ARR, SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_FLOAT };
    static const uint32_t a_wp_s[]  = { SKSE_VM_INT, SKSE_VM_STRING_ARR, SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_STRING };
    static const uint32_t a_wp_F[]  = { SKSE_VM_INT, SKSE_TYPE_FORM_ARR_MARKER, SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_INT, SKSE_TYPE_FORM_MARKER };
    static const uint32_t a_F[]     = { SKSE_TYPE_FORM_MARKER };
    static const uint32_t a_sFi[]   = { SKSE_VM_STRING, SKSE_TYPE_FORM_MARKER, SKSE_VM_INT };
    static const uint32_t a_Fs[]    = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING };
    static const uint32_t a_Fsi[]   = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING, SKSE_VM_INT };
    static const uint32_t a_Fsf[]   = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING, SKSE_VM_FLOAT };
    static const uint32_t a_Fss[]   = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING, SKSE_VM_STRING };
    static const uint32_t a_FsF[]   = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING, SKSE_TYPE_FORM_MARKER };
    static const uint32_t a_Fsib[]  = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING, SKSE_VM_INT, SKSE_VM_BOOL };
    static const uint32_t a_Fsfb[]  = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING, SKSE_VM_FLOAT, SKSE_VM_BOOL };
    static const uint32_t a_Fssb[]  = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_BOOL };
    static const uint32_t a_FsFb[]  = { SKSE_TYPE_FORM_MARKER, SKSE_VM_STRING, SKSE_TYPE_FORM_MARKER, SKSE_VM_BOOL };

    // JContainers
    skse_reg_papyrus_fn(c, reg, "JContainers", "APIVersion",                  1, SKSE_VM_INT,        0, NULL, fn_JC_APIVersion);
    skse_reg_papyrus_fn(c, reg, "JContainers", "featureVersion",              1, SKSE_VM_INT,        0, NULL, fn_JC_featureVersion);
    skse_reg_papyrus_fn(c, reg, "JContainers", "isInstalled",                 1, SKSE_VM_BOOL,       0, NULL, fn_JC_isInstalled);
    skse_reg_papyrus_fn(c, reg, "JContainers", "fileExistsAtPath",            1, SKSE_VM_BOOL,       1, a_s,  fn_JC_fileExistsAtPath);
    skse_reg_papyrus_fn(c, reg, "JContainers", "contentsOfDirectoryAtPath",   1, SKSE_VM_STRING_ARR, 2, a_ss, fn_JC_contentsOfDirectoryAtPath);
    skse_reg_papyrus_fn(c, reg, "JContainers", "removeFileAtPath",            1, SKSE_VM_NONE,       1, a_s,  fn_JC_removeFileAtPath);
    skse_reg_papyrus_fn(c, reg, "JContainers", "userDirectory",               1, SKSE_VM_STRING,     0, NULL, fn_JC_userDirectory);

    // JValue
    skse_reg_papyrus_fn(c, reg, "JValue", "retain",                1, SKSE_VM_INT,           2, a_is,   fn_JV_retain);
    skse_reg_papyrus_fn(c, reg, "JValue", "release",               1, SKSE_VM_INT,           1, a_i,    fn_JV_release);
    skse_reg_papyrus_fn(c, reg, "JValue", "releaseAndZero",        1, SKSE_VM_INT,           1, a_i,    fn_JV_releaseAndZero);
    skse_reg_papyrus_fn(c, reg, "JValue", "zeroLifetime",          1, SKSE_VM_INT,           1, a_i,    fn_JV_zeroLifetime);
    skse_reg_papyrus_fn(c, reg, "JValue", "addToPool",             1, SKSE_VM_INT,           2, a_is,   fn_JV_addToPool);
    skse_reg_papyrus_fn(c, reg, "JValue", "cleanPool",             1, SKSE_VM_NONE,          1, a_s,    fn_JV_cleanPool);
    skse_reg_papyrus_fn(c, reg, "JValue", "releaseObjectsWithTag", 1, SKSE_VM_NONE,          1, a_s,    fn_JV_releaseObjectsWithTag);
    skse_reg_papyrus_fn(c, reg, "JValue", "isExists",              1, SKSE_VM_BOOL,          1, a_i,    fn_JV_isExists);
    skse_reg_papyrus_fn(c, reg, "JValue", "isArray",               1, SKSE_VM_BOOL,          1, a_i,    fn_JV_isArray);
    skse_reg_papyrus_fn(c, reg, "JValue", "isMap",                 1, SKSE_VM_BOOL,          1, a_i,    fn_JV_isMap);
    skse_reg_papyrus_fn(c, reg, "JValue", "isFormMap",             1, SKSE_VM_BOOL,          1, a_i,    fn_JV_isFormMap);
    skse_reg_papyrus_fn(c, reg, "JValue", "isIntegerMap",          1, SKSE_VM_BOOL,          1, a_i,    fn_JV_isIntegerMap);
    skse_reg_papyrus_fn(c, reg, "JValue", "empty",                 1, SKSE_VM_BOOL,          1, a_i,    fn_JV_empty);
    skse_reg_papyrus_fn(c, reg, "JValue", "count",                 1, SKSE_VM_INT,           1, a_i,    fn_JV_count);
    skse_reg_papyrus_fn(c, reg, "JValue", "clear",                 1, SKSE_VM_NONE,          1, a_i,    fn_JV_clear);
    skse_reg_papyrus_fn(c, reg, "JValue", "readFromFile",          1, SKSE_VM_INT,           1, a_s,    fn_JV_readFromFile);
    skse_reg_papyrus_fn(c, reg, "JValue", "readFromDirectory",     1, SKSE_VM_INT,           2, a_ss,   fn_JV_readFromDirectory);
    skse_reg_papyrus_fn(c, reg, "JValue", "objectFromPrototype",   1, SKSE_VM_INT,           1, a_s,    fn_JV_objectFromPrototype);
    skse_reg_papyrus_fn(c, reg, "JValue", "writeToFile",           1, SKSE_VM_NONE,          2, a_is,   fn_JV_writeToFile);
    skse_reg_papyrus_fn(c, reg, "JValue", "shallowCopy",           1, SKSE_VM_INT,           1, a_i,    fn_JV_shallowCopy);
    skse_reg_papyrus_fn(c, reg, "JValue", "deepCopy",              1, SKSE_VM_INT,           1, a_i,    fn_JV_deepCopy);
    skse_reg_papyrus_fn(c, reg, "JValue", "hasPath",               1, SKSE_VM_BOOL,          2, a_is,   fn_JV_hasPath);
    skse_reg_papyrus_fn(c, reg, "JValue", "solvedValueType",       1, SKSE_VM_INT,           2, a_is,   fn_JV_solvedValueType);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveFlt",              1, SKSE_VM_FLOAT,         3, a_isf,  fn_JV_solveFlt);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveInt",              1, SKSE_VM_INT,           3, a_isi,  fn_JV_solveInt);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveStr",              1, SKSE_VM_STRING,        3, a_iss,  fn_JV_solveStr);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveObj",              1, SKSE_VM_INT,           3, a_isi,  fn_JV_solveObj);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveForm",             1, SKSE_TYPE_FORM_MARKER, 3, a_isF,  fn_JV_solveForm);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveFltSetter",        1, SKSE_VM_BOOL,          4, a_isfb, fn_JV_solveFltSetter);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveIntSetter",        1, SKSE_VM_BOOL,          4, a_isib, fn_JV_solveIntSetter);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveStrSetter",        1, SKSE_VM_BOOL,          4, a_issb, fn_JV_solveStrSetter);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveObjSetter",        1, SKSE_VM_BOOL,          4, a_isib, fn_JV_solveObjSetter);
    skse_reg_papyrus_fn(c, reg, "JValue", "solveFormSetter",       1, SKSE_VM_BOOL,          4, a_isFb, fn_JV_solveFormSetter);
    skse_reg_papyrus_fn(c, reg, "JValue", "enableAPILog",          1, SKSE_VM_NONE,          1, a_b,    fn_JV_enableAPILog);
    skse_reg_papyrus_fn(c, reg, "JValue", "evalLuaFlt",            1, SKSE_VM_FLOAT,         3, a_isf,  fn_JV_evalLuaFlt);
    skse_reg_papyrus_fn(c, reg, "JValue", "evalLuaInt",            1, SKSE_VM_INT,           3, a_isi,  fn_JV_evalLuaInt);
    skse_reg_papyrus_fn(c, reg, "JValue", "evalLuaStr",            1, SKSE_VM_STRING,        3, a_iss,  fn_JV_evalLuaStr);
    skse_reg_papyrus_fn(c, reg, "JValue", "evalLuaObj",            1, SKSE_VM_INT,           3, a_isi,  fn_JV_evalLuaObj);
    skse_reg_papyrus_fn(c, reg, "JValue", "evalLuaForm",           1, SKSE_TYPE_FORM_MARKER, 3, a_isF,  fn_JV_evalLuaForm);

    // JArray
    skse_reg_papyrus_fn(c, reg, "JArray", "object",              1, SKSE_VM_INT,               0, NULL,   fn_JA_object);
    skse_reg_papyrus_fn(c, reg, "JArray", "objectWithSize",      1, SKSE_VM_INT,               1, a_i,    fn_JA_objectWithSize);
    skse_reg_papyrus_fn(c, reg, "JArray", "objectWithInts",      1, SKSE_VM_INT,               1, a_ia,   fn_JA_objectWithInts);
    skse_reg_papyrus_fn(c, reg, "JArray", "objectWithStrings",   1, SKSE_VM_INT,               1, a_sa,   fn_JA_objectWithStrings);
    skse_reg_papyrus_fn(c, reg, "JArray", "objectWithFloats",    1, SKSE_VM_INT,               1, a_fa,   fn_JA_objectWithFloats);
    skse_reg_papyrus_fn(c, reg, "JArray", "objectWithBooleans",  1, SKSE_VM_INT,               1, a_ba,   fn_JA_objectWithBooleans);
    skse_reg_papyrus_fn(c, reg, "JArray", "objectWithForms",     1, SKSE_VM_INT,               1, a_Fa,   fn_JA_objectWithForms);
    skse_reg_papyrus_fn(c, reg, "JArray", "subArray",            1, SKSE_VM_INT,               3, a_iii,  fn_JA_subArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "addFromArray",        1, SKSE_VM_NONE,              3, a_iii,  fn_JA_addFromArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "addFromFormList",     1, SKSE_VM_NONE,              3, a_iFLi, fn_JA_addFromFormList);
    skse_reg_papyrus_fn(c, reg, "JArray", "getInt",              1, SKSE_VM_INT,               3, a_iii,  fn_JA_getInt);
    skse_reg_papyrus_fn(c, reg, "JArray", "getFlt",              1, SKSE_VM_FLOAT,             3, a_iif,  fn_JA_getFlt);
    skse_reg_papyrus_fn(c, reg, "JArray", "getStr",              1, SKSE_VM_STRING,            3, a_iis,  fn_JA_getStr);
    skse_reg_papyrus_fn(c, reg, "JArray", "getObj",              1, SKSE_VM_INT,               3, a_iii,  fn_JA_getObj);
    skse_reg_papyrus_fn(c, reg, "JArray", "getForm",             1, SKSE_TYPE_FORM_MARKER,     3, a_iiF,  fn_JA_getForm);
    skse_reg_papyrus_fn(c, reg, "JArray", "asIntArray",          1, SKSE_VM_INT_ARR,           1, a_i,    fn_JA_asIntArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "asFloatArray",        1, SKSE_VM_FLOAT_ARR,         1, a_i,    fn_JA_asFloatArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "asStringArray",       1, SKSE_VM_STRING_ARR,        1, a_i,    fn_JA_asStringArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "asFormArray",         1, SKSE_TYPE_FORM_ARR_MARKER, 1, a_i,    fn_JA_asFormArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "findInt",             1, SKSE_VM_INT,               3, a_iii,  fn_JA_findInt);
    skse_reg_papyrus_fn(c, reg, "JArray", "findFlt",             1, SKSE_VM_INT,               3, a_ifi,  fn_JA_findFlt);
    skse_reg_papyrus_fn(c, reg, "JArray", "findStr",             1, SKSE_VM_INT,               3, a_isi,  fn_JA_findStr);
    skse_reg_papyrus_fn(c, reg, "JArray", "findObj",             1, SKSE_VM_INT,               3, a_iii,  fn_JA_findObj);
    skse_reg_papyrus_fn(c, reg, "JArray", "findForm",            1, SKSE_VM_INT,               3, a_iFi,  fn_JA_findForm);
    skse_reg_papyrus_fn(c, reg, "JArray", "setInt",              1, SKSE_VM_NONE,              3, a_iii,  fn_JA_setInt);
    skse_reg_papyrus_fn(c, reg, "JArray", "setFlt",              1, SKSE_VM_NONE,              3, a_iif,  fn_JA_setFlt);
    skse_reg_papyrus_fn(c, reg, "JArray", "setStr",              1, SKSE_VM_NONE,              3, a_iis,  fn_JA_setStr);
    skse_reg_papyrus_fn(c, reg, "JArray", "setObj",              1, SKSE_VM_NONE,              3, a_iii,  fn_JA_setObj);
    skse_reg_papyrus_fn(c, reg, "JArray", "setForm",             1, SKSE_VM_NONE,              3, a_iiF,  fn_JA_setForm);
    skse_reg_papyrus_fn(c, reg, "JArray", "addInt",              1, SKSE_VM_NONE,              3, a_iii,  fn_JA_addInt);
    skse_reg_papyrus_fn(c, reg, "JArray", "addFlt",              1, SKSE_VM_NONE,              3, a_ifi,  fn_JA_addFlt);
    skse_reg_papyrus_fn(c, reg, "JArray", "addStr",              1, SKSE_VM_NONE,              3, a_isi,  fn_JA_addStr);
    skse_reg_papyrus_fn(c, reg, "JArray", "addObj",              1, SKSE_VM_NONE,              3, a_iii,  fn_JA_addObj);
    skse_reg_papyrus_fn(c, reg, "JArray", "addForm",             1, SKSE_VM_NONE,              3, a_iFi,  fn_JA_addForm);
    skse_reg_papyrus_fn(c, reg, "JArray", "count",               1, SKSE_VM_INT,               1, a_i,    fn_JV_count);
    skse_reg_papyrus_fn(c, reg, "JArray", "clear",               1, SKSE_VM_NONE,              1, a_i,    fn_JV_clear);
    skse_reg_papyrus_fn(c, reg, "JArray", "eraseIndex",          1, SKSE_VM_NONE,              2, a_ii,   fn_JA_eraseIndex);
    skse_reg_papyrus_fn(c, reg, "JArray", "eraseRange",          1, SKSE_VM_NONE,              3, a_iii,  fn_JA_eraseRange);
    skse_reg_papyrus_fn(c, reg, "JArray", "valueType",           1, SKSE_VM_INT,               2, a_ii,   fn_JA_valueType);
    skse_reg_papyrus_fn(c, reg, "JArray", "swapItems",           1, SKSE_VM_NONE,              3, a_iii,  fn_JA_swapItems);
    skse_reg_papyrus_fn(c, reg, "JArray", "sort",                1, SKSE_VM_INT,               1, a_i,    fn_JA_sort);
    skse_reg_papyrus_fn(c, reg, "JArray", "unique",              1, SKSE_VM_INT,               1, a_i,    fn_JA_unique);
    skse_reg_papyrus_fn(c, reg, "JArray", "reverse",             1, SKSE_VM_INT,               1, a_i,    fn_JA_reverse);
    skse_reg_papyrus_fn(c, reg, "JArray", "writeToIntegerPArray",1, SKSE_VM_BOOL,              6, a_wp_i, fn_JA_writeToIntegerPArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "writeToFloatPArray",  1, SKSE_VM_BOOL,              6, a_wp_f, fn_JA_writeToFloatPArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "writeToStringPArray", 1, SKSE_VM_BOOL,              6, a_wp_s, fn_JA_writeToStringPArray);
    skse_reg_papyrus_fn(c, reg, "JArray", "writeToFormPArray",   1, SKSE_VM_BOOL,              6, a_wp_F, fn_JA_writeToFormPArray);

    // JMap / JIntMap / JFormMap
    reg_map_class(c, reg, "JMap",     SKSE_VM_STRING,        SKSE_VM_STRING_ARR,
                  fn_JM_object, fn_JM_getInt, fn_JM_getFlt, fn_JM_getStr, fn_JM_getObj, fn_JM_getForm,
                  fn_JM_setInt, fn_JM_setFlt, fn_JM_setStr, fn_JM_setObj, fn_JM_setForm,
                  fn_JM_hasKey, fn_JM_valueType, fn_JM_allKeys, fn_JM_allKeysPArray, fn_JM_allValues,
                  fn_JM_removeKey, fn_JM_nextKey, fn_JM_getNthKey);
    reg_map_class(c, reg, "JIntMap",  SKSE_VM_INT,           SKSE_VM_INT_ARR,
                  fn_JIM_object, fn_JIM_getInt, fn_JIM_getFlt, fn_JIM_getStr, fn_JIM_getObj, fn_JIM_getForm,
                  fn_JIM_setInt, fn_JIM_setFlt, fn_JIM_setStr, fn_JIM_setObj, fn_JIM_setForm,
                  fn_JIM_hasKey, fn_JIM_valueType, fn_JIM_allKeys, fn_JIM_allKeysPArray, fn_JIM_allValues,
                  fn_JIM_removeKey, fn_JIM_nextKey, fn_JIM_getNthKey);
    reg_map_class(c, reg, "JFormMap", SKSE_TYPE_FORM_MARKER, SKSE_TYPE_FORM_ARR_MARKER,
                  fn_JFM_object, fn_JFM_getInt, fn_JFM_getFlt, fn_JFM_getStr, fn_JFM_getObj, fn_JFM_getForm,
                  fn_JFM_setInt, fn_JFM_setFlt, fn_JFM_setStr, fn_JFM_setObj, fn_JFM_setForm,
                  fn_JFM_hasKey, fn_JFM_valueType, fn_JFM_allKeys, fn_JFM_allKeysPArray, fn_JFM_allValues,
                  fn_JFM_removeKey, fn_JFM_nextKey, fn_JFM_getNthKey);

    // JDB
    skse_reg_papyrus_fn(c, reg, "JDB", "solveFlt",       1, SKSE_VM_FLOAT,         2, a_sf,  fn_JDB_solveFlt);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveInt",       1, SKSE_VM_INT,           2, a_si,  fn_JDB_solveInt);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveStr",       1, SKSE_VM_STRING,        2, a_ss,  fn_JDB_solveStr);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveObj",       1, SKSE_VM_INT,           2, a_si,  fn_JDB_solveObj);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveForm",      1, SKSE_TYPE_FORM_MARKER, 2, a_sF,  fn_JDB_solveForm);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveFltSetter", 1, SKSE_VM_BOOL,          3, a_sfb, fn_JDB_solveFltSetter);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveIntSetter", 1, SKSE_VM_BOOL,          3, a_sib, fn_JDB_solveIntSetter);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveStrSetter", 1, SKSE_VM_BOOL,          3, a_ssb, fn_JDB_solveStrSetter);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveObjSetter", 1, SKSE_VM_BOOL,          3, a_sib, fn_JDB_solveObjSetter);
    skse_reg_papyrus_fn(c, reg, "JDB", "solveFormSetter",1, SKSE_VM_BOOL,          3, a_sFb, fn_JDB_solveFormSetter);
    skse_reg_papyrus_fn(c, reg, "JDB", "setObj",         1, SKSE_VM_NONE,          2, a_si,  fn_JDB_setObj);
    skse_reg_papyrus_fn(c, reg, "JDB", "hasPath",        1, SKSE_VM_BOOL,          1, a_s,   fn_JDB_hasPath);
    skse_reg_papyrus_fn(c, reg, "JDB", "allKeys",        1, SKSE_VM_INT,           0, NULL,  fn_JDB_allKeys);
    skse_reg_papyrus_fn(c, reg, "JDB", "allValues",      1, SKSE_VM_INT,           0, NULL,  fn_JDB_allValues);
    skse_reg_papyrus_fn(c, reg, "JDB", "writeToFile",    1, SKSE_VM_NONE,          1, a_s,   fn_JDB_writeToFile);
    skse_reg_papyrus_fn(c, reg, "JDB", "root",           1, SKSE_VM_INT,           0, NULL,  fn_JDB_root);

    // JFormDB
    skse_reg_papyrus_fn(c, reg, "JFormDB", "setEntry",       1, SKSE_VM_NONE,          3, a_sFi,  fn_JFDB_setEntry);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "makeEntries",    1, SKSE_VM_INT,           1, a_s,    fn_JFDB_makeEntries);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "findEntry",      1, SKSE_VM_INT,           2, a_sF,   fn_JFDB_findEntry);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveFlt",       1, SKSE_VM_FLOAT,         3, a_Fsf,  fn_JFDB_solveFlt);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveInt",       1, SKSE_VM_INT,           3, a_Fsi,  fn_JFDB_solveInt);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveStr",       1, SKSE_VM_STRING,        3, a_Fss,  fn_JFDB_solveStr);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveObj",       1, SKSE_VM_INT,           3, a_Fsi,  fn_JFDB_solveObj);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveForm",      1, SKSE_TYPE_FORM_MARKER, 3, a_FsF,  fn_JFDB_solveForm);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveFltSetter", 1, SKSE_VM_BOOL,          4, a_Fsfb, fn_JFDB_solveFltSetter);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveIntSetter", 1, SKSE_VM_BOOL,          4, a_Fsib, fn_JFDB_solveIntSetter);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveStrSetter", 1, SKSE_VM_BOOL,          4, a_Fssb, fn_JFDB_solveStrSetter);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveObjSetter", 1, SKSE_VM_BOOL,          4, a_Fsib, fn_JFDB_solveObjSetter);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "solveFormSetter",1, SKSE_VM_BOOL,          4, a_FsFb, fn_JFDB_solveFormSetter);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "hasPath",        1, SKSE_VM_BOOL,          2, a_Fs,   fn_JFDB_hasPath);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "allKeys",        1, SKSE_VM_INT,           2, a_Fs,   fn_JFDB_allKeys);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "allValues",      1, SKSE_VM_INT,           2, a_Fs,   fn_JFDB_allValues);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "getInt",         1, SKSE_VM_INT,           2, a_Fs,   fn_JFDB_getInt);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "getFlt",         1, SKSE_VM_FLOAT,         2, a_Fs,   fn_JFDB_getFlt);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "getStr",         1, SKSE_VM_STRING,        2, a_Fs,   fn_JFDB_getStr);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "getObj",         1, SKSE_VM_INT,           2, a_Fs,   fn_JFDB_getObj);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "getForm",        1, SKSE_TYPE_FORM_MARKER, 2, a_Fs,   fn_JFDB_getForm);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "setInt",         1, SKSE_VM_NONE,          3, a_Fsi,  fn_JFDB_setInt);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "setFlt",         1, SKSE_VM_NONE,          3, a_Fsf,  fn_JFDB_setFlt);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "setStr",         1, SKSE_VM_NONE,          3, a_Fss,  fn_JFDB_setStr);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "setObj",         1, SKSE_VM_NONE,          3, a_Fsi,  fn_JFDB_setObj);
    skse_reg_papyrus_fn(c, reg, "JFormDB", "setForm",        1, SKSE_VM_NONE,          3, a_FsF,  fn_JFDB_setForm);

    // JString
    skse_reg_papyrus_fn(c, reg, "JString", "wrap",                   1, SKSE_VM_INT,           2, a_si, fn_JS_wrap);
    skse_reg_papyrus_fn(c, reg, "JString", "encodeFormToString",     1, SKSE_VM_STRING,        1, a_F,  fn_JS_encodeFormToString);
    skse_reg_papyrus_fn(c, reg, "JString", "decodeFormStringToForm", 1, SKSE_TYPE_FORM_MARKER, 1, a_s,  fn_JS_decodeFormStringToForm);
    skse_reg_papyrus_fn(c, reg, "JString", "generateUUID",           1, SKSE_VM_STRING,        0, NULL, fn_JS_generateUUID);
}
