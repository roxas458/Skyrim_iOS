#include "skse_papyrus.h"
#include "skse_papyrus_internal.h"
#include "skse_plugins.h"
#include "skse_guest.h"
#include "skse_events.h"
#include "skse_scaleform.h"
#include <ctype.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define MAX_PAPYRUS_FNS 4096

typedef struct {
    const char *cls;
    const char *name;
    SKSEPapyrusFn fn;
    uint32_t ret_form_type;
} RegisteredPapyrusFn;

static RegisteredPapyrusFn g_papyrus_fns[MAX_PAPYRUS_FNS];
static uint32_t            g_papyrus_count;
static uint32_t            g_papyrus_vtbl_va;
static int                 g_papyrus_registered;
static uint8_t             g_skse_held_keys[256];
static pthread_mutex_t     g_custom_menu_lock = PTHREAD_MUTEX_INITIALIZER;
static int                 g_custom_menu_registered;
static char                g_custom_menu_swf[260];
static uint32_t            g_custom_menu_flags;

static pthread_mutex_t     g_mod_cache_lock = PTHREAD_MUTEX_INITIALIZER;
static char                g_mod_cache_names[256][260];
static uint8_t             g_mod_cache_present[256];

void skse_papyrus_reset(void) {
    memset(g_papyrus_fns, 0, sizeof(g_papyrus_fns));
    memset(g_skse_held_keys, 0, sizeof(g_skse_held_keys));
    g_papyrus_count = 0;
    g_papyrus_vtbl_va = 0;
    g_papyrus_registered = 0;
    pthread_mutex_lock(&g_custom_menu_lock);
    g_custom_menu_registered = 0;
    g_custom_menu_swf[0] = '\0';
    g_custom_menu_flags = 0;
    pthread_mutex_unlock(&g_custom_menu_lock);
    pthread_mutex_lock(&g_mod_cache_lock);
    memset(g_mod_cache_names, 0, sizeof(g_mod_cache_names));
    memset(g_mod_cache_present, 0, sizeof(g_mod_cache_present));
    pthread_mutex_unlock(&g_mod_cache_lock);
    skse_p4b_reset();
    skse_plugins_reset();
}

uint32_t skse_papyrus_registered_count(void) {
    return g_papyrus_count;
}

// ---- Argument & Return Value Helpers ----

static uint32_t ctx_raw_arg(PapyrusCtx *ctx, int idx) {
    if (!ctx || !ctx->frame || idx < 0) return 0;
    uint32_t a[3] = { ctx->frame, (uint32_t)idx, ctx->page_off };
    return skse_call_thiscall(ctx->c, TESV_FRAME_GET_ARG, G32(ctx->frame), 3, a);
}

static uint32_t normalize_vm_type(uint32_t raw) {
    if (raw < 0x10u) return raw;
    if (raw >= 0x0bu && raw <= 0x0fu) return raw;
    return (raw & 1u) ? SKSE_VM_VAR_ARR : SKSE_VM_IDENT;
}

static int32_t ctx_int(PapyrusCtx *ctx, int idx, int32_t def) {
    uint32_t v = ctx_raw_arg(ctx, idx);
    if (!v) return def;
    uint32_t t = normalize_vm_type(G32(v));
    if (t == SKSE_VM_INT) return (int32_t)G32(v + 4u);
    if (t == SKSE_VM_FLOAT) {
        float f = 0.0f;
        uint32_t bits = G32(v + 4u);
        memcpy(&f, &bits, 4);
        return (int32_t)f;
    }
    if (t == SKSE_VM_BOOL) return G32(v + 4u) ? 1 : 0;
    return def;
}

static float ctx_float(PapyrusCtx *ctx, int idx, float def) {
    uint32_t v = ctx_raw_arg(ctx, idx);
    if (!v) return def;
    uint32_t t = normalize_vm_type(G32(v));
    if (t == SKSE_VM_FLOAT) {
        float f = 0.0f;
        uint32_t bits = G32(v + 4u);
        memcpy(&f, &bits, 4);
        return f;
    }
    if (t == SKSE_VM_INT) return (float)(int32_t)G32(v + 4u);
    if (t == SKSE_VM_BOOL) return G32(v + 4u) ? 1.0f : 0.0f;
    return def;
}

static int ctx_bool(PapyrusCtx *ctx, int idx, int def) {
    uint32_t v = ctx_raw_arg(ctx, idx);
    if (!v) return def;
    uint32_t t = normalize_vm_type(G32(v));
    if (t == SKSE_VM_BOOL || t == SKSE_VM_INT) return G32(v + 4u) != 0;
    return def;
}

static const char *ctx_str(PapyrusCtx *ctx, int idx) {
    uint32_t v = ctx_raw_arg(ctx, idx);
    if (!v) return "";
    if (normalize_vm_type(G32(v)) != SKSE_VM_STRING) return "";
    uint32_t p = G32(v + 4u);
    return p ? GSTR(p) : "";
}

static uint32_t ctx_form(PapyrusCtx *ctx, int idx) {
    uint32_t v = ctx_raw_arg(ctx, idx);
    if (!v || !ctx->reg) return 0;
    return skse_unpack_form(ctx->c, v, ctx->reg);
}

static uint32_t ctx_self_form(PapyrusCtx *ctx) {
    if (!ctx || !ctx->base_val || !ctx->reg) return 0;
    return skse_unpack_form(ctx->c, ctx->base_val, ctx->reg);
}

static uint64_t ctx_self_handle(PapyrusCtx *ctx) {
    if (!ctx || !ctx->base_val || !MEM) return 0;
    uint32_t tp = G32(ctx->base_val + 0u);
    if (tp < 0x10u || (tp & 1u)) return 0;
    uint32_t obj = G32(ctx->base_val + 4u);
    if (!obj) return 0;
    uint32_t lo = G32(obj + 0x10u);
    uint32_t hi = G32(obj + 0x14u);
    return ((uint64_t)hi << 32) | (uint64_t)lo;
}

static void ctx_ret_bool(PapyrusCtx *ctx, int b) {
    uint32_t tmp = gmalloc(8);
    if (!tmp) return;
    P32(tmp, SKSE_VM_BOOL);
    P32(tmp + 4u, b ? 1u : 0u);
    skse_vm_value_assign(ctx->c, ctx->res_val, tmp);
    gfree(tmp);
}

static void ctx_ret_int(PapyrusCtx *ctx, int32_t val) {
    uint32_t tmp = gmalloc(8);
    if (!tmp) return;
    P32(tmp, SKSE_VM_INT);
    P32(tmp + 4u, (uint32_t)val);
    skse_vm_value_assign(ctx->c, ctx->res_val, tmp);
    gfree(tmp);
}

static void ctx_ret_float(PapyrusCtx *ctx, float val) {
    uint32_t tmp = gmalloc(8);
    if (!tmp) return;
    uint32_t bits = 0;
    memcpy(&bits, &val, 4);
    P32(tmp, SKSE_VM_FLOAT);
    P32(tmp + 4u, bits);
    skse_vm_value_assign(ctx->c, ctx->res_val, tmp);
    gfree(tmp);
}

static void ctx_ret_str(PapyrusCtx *ctx, const char *s) {
    uint32_t tmp = gmalloc(8);
    if (!tmp) return;
    P32(tmp, SKSE_VM_STRING);
    skse_fixed_string_init(ctx->c, tmp + 4u, s ? s : "");
    skse_vm_value_assign(ctx->c, ctx->res_val, tmp);
    skse_vm_value_destroy(ctx->c, tmp);
    gfree(tmp);
}

static void ctx_ret_form(PapyrusCtx *ctx, uint32_t form_ptr) {
    uint32_t tmp = gmalloc(8);
    if (!tmp) return;
    P32(tmp, 0);
    P32(tmp + 4u, 0);
    if (form_ptr && ctx->reg) {
        skse_pack_form_typed(ctx->c, ctx->reg, tmp, form_ptr, ctx->ret_form_type);
    }
    skse_vm_value_assign(ctx->c, ctx->res_val, tmp);
    skse_vm_value_destroy(ctx->c, tmp);
    gfree(tmp);
}

static void ctx_ret_array(PapyrusCtx *ctx, uint32_t arr_type, uint32_t arr_ptr) {
    if (!arr_ptr) return;
    uint32_t tmp = gmalloc(8);
    if (!tmp) return;
    P32(tmp, arr_type);
    P32(tmp + 4u, arr_ptr);
    skse_vm_value_assign(ctx->c, ctx->res_val, tmp);
    skse_vm_value_destroy(ctx->c, tmp);
    gfree(tmp);
}

// ---- Shared array helpers (used by the phase 3/4 class files) ----

static uint32_t ctx_arr(PapyrusCtx *ctx, int idx, uint32_t *out_len) {
    if (out_len) *out_len = 0;
    uint32_t v = ctx_raw_arg(ctx, idx);
    if (!v) return 0;
    uint32_t t = G32(v);
    int is_arr = (t >= 0x0bu && t <= 0x0fu) || (t >= 0x10u && (t & 1u));
    if (!is_arr) return 0;
    uint32_t arr = G32(v + 4u);
    if (!skse_valid_ptr(arr)) return 0;
    uint32_t len = G32(arr + 0x08u);
    if (len > 0x10000u) return 0;
    if (out_len) *out_len = len;
    return arr;
}

static uint32_t arr_elem(uint32_t arr, uint32_t idx) {
    if (!skse_valid_ptr(arr)) return 0;
    if (idx >= G32(arr + 0x08u)) return 0;
    return arr + 0x14u + idx * 8u;
}

static uint32_t build_array(PapyrusCtx *ctx, uint32_t elem_type, uint32_t n) {
    if (n > 4096u) n = 4096u;
    return skse_vm_create_array(ctx->c, elem_type, n);
}

static void ret_scalar_array(PapyrusCtx *ctx, uint32_t elem_type, const void *vals, uint32_t n,
                             uint32_t stride) {
    if (n > 4096u) n = 4096u;
    uint32_t arr = build_array(ctx, elem_type, n);
    if (!arr) return;
    uint32_t tmp = gmalloc(8);
    if (tmp) {
        for (uint32_t i = 0; i < n; i++) {
            uint32_t bits = 0;
            memcpy(&bits, (const uint8_t *)vals + (size_t)i * stride, stride);
            if (stride == 1) bits = bits ? 1u : 0u;
            P32(tmp, elem_type);
            P32(tmp + 4u, bits);
            skse_vm_value_assign(ctx->c, arr + 0x14u + i * 8u, tmp);
        }
        gfree(tmp);
    }
    ctx_ret_array(ctx, elem_type + 10u, arr);
}

uint32_t skse_ctx_arr(PapyrusCtx *ctx, int idx, uint32_t *out_len) { return ctx_arr(ctx, idx, out_len); }
uint32_t skse_arr_elem(uint32_t arr, uint32_t idx)                 { return arr_elem(arr, idx); }

int32_t skse_arr_int(uint32_t arr, uint32_t idx, int32_t def) {
    uint32_t e = arr_elem(arr, idx);
    if (!e) return def;
    uint32_t t = normalize_vm_type(G32(e));
    if (t == SKSE_VM_INT || t == SKSE_VM_BOOL) return (int32_t)G32(e + 4u);
    if (t == SKSE_VM_FLOAT) {
        float f = 0.0f; uint32_t bits = G32(e + 4u);
        memcpy(&f, &bits, 4);
        return (int32_t)f;
    }
    return def;
}

float skse_arr_float(uint32_t arr, uint32_t idx, float def) {
    uint32_t e = arr_elem(arr, idx);
    if (!e) return def;
    uint32_t t = normalize_vm_type(G32(e));
    if (t == SKSE_VM_FLOAT) {
        float f = 0.0f; uint32_t bits = G32(e + 4u);
        memcpy(&f, &bits, 4);
        return f;
    }
    if (t == SKSE_VM_INT || t == SKSE_VM_BOOL) return (float)(int32_t)G32(e + 4u);
    return def;
}

uint32_t skse_arr_form(PapyrusCtx *ctx, uint32_t arr, uint32_t idx) {
    uint32_t e = arr_elem(arr, idx);
    if (!e || !ctx->reg) return 0;
    return skse_unpack_form(ctx->c, e, ctx->reg);
}

const char *skse_arr_str(uint32_t arr, uint32_t idx) {
    uint32_t e = arr_elem(arr, idx);
    if (!e) return "";
    if (normalize_vm_type(G32(e)) != SKSE_VM_STRING) return "";
    uint32_t p = G32(e + 4u);
    return p ? GSTR(p) : "";
}

int skse_arr_bool(uint32_t arr, uint32_t idx, int def) {
    uint32_t e = arr_elem(arr, idx);
    if (!e) return def;
    uint32_t t = normalize_vm_type(G32(e));
    if (t == SKSE_VM_BOOL || t == SKSE_VM_INT) return G32(e + 4u) != 0;
    return def;
}

void skse_arr_set_int(PapyrusCtx *ctx, uint32_t arr, uint32_t idx, int32_t val) {
    uint32_t e = arr_elem(arr, idx);
    if (!ctx || !ctx->c || !e) return;
    uint32_t tmp = gmalloc(8u);
    if (!tmp) return;
    P32(tmp, SKSE_VM_INT);
    P32(tmp + 4u, (uint32_t)val);
    skse_vm_value_assign(ctx->c, e, tmp);
    gfree(tmp);
}

void skse_arr_set_float(PapyrusCtx *ctx, uint32_t arr, uint32_t idx, float val) {
    uint32_t e = arr_elem(arr, idx);
    if (!ctx || !ctx->c || !e) return;
    uint32_t tmp = gmalloc(8u);
    if (!tmp) return;
    uint32_t bits = 0u;
    memcpy(&bits, &val, 4);
    P32(tmp, SKSE_VM_FLOAT);
    P32(tmp + 4u, bits);
    skse_vm_value_assign(ctx->c, e, tmp);
    gfree(tmp);
}

void skse_arr_set_str(PapyrusCtx *ctx, uint32_t arr, uint32_t idx, const char *val) {
    uint32_t e = arr_elem(arr, idx);
    if (!ctx || !ctx->c || !e) return;
    uint32_t tmp = gmalloc(8u);
    if (!tmp) return;
    P32(tmp, SKSE_VM_STRING);
    skse_fixed_string_init(ctx->c, tmp + 4u, val ? val : "");
    skse_vm_value_assign(ctx->c, e, tmp);
    skse_vm_value_destroy(ctx->c, tmp);
    gfree(tmp);
}

void skse_arr_set_form(PapyrusCtx *ctx, uint32_t arr, uint32_t idx, uint32_t form_ptr) {
    uint32_t e = arr_elem(arr, idx);
    if (!ctx || !ctx->c || !e) return;
    uint32_t tmp = gmalloc(8u);
    if (!tmp) return;
    P32(tmp, 0u);
    P32(tmp + 4u, 0u);
    if (form_ptr && ctx->reg) {
        skse_pack_form_typed(ctx->c, ctx->reg, tmp, form_ptr, 0u);
    }
    skse_vm_value_assign(ctx->c, e, tmp);
    skse_vm_value_destroy(ctx->c, tmp);
    gfree(tmp);
}

uint32_t skse_form_id_of(uint32_t form_ptr) {
    return skse_valid_ptr(form_ptr) ? G32(form_ptr + 0x0Cu) : 0u;
}

static void refresh_mod_cache_locked(void) {
    if (!MEM) return;
    uint32_t dh = G32(TESV_DATAHANDLER_PTR);
    if (!skse_valid_ptr(dh)) return;
    uint32_t node = dh + 0x694u;
    int guard = 0;
    while (skse_valid_ptr(node) && guard++ < 512) {
        uint32_t mod_info = G32(node + 0u);
        if (skse_valid_ptr(mod_info)) {
            uint8_t idx = MEM[mod_info + 0x40Cu];
            if (idx < 0xFFu) {
                const char *nm = GSTR(mod_info + 0x20u);
                if (nm && nm[0]) {
                    snprintf(g_mod_cache_names[idx], sizeof(g_mod_cache_names[idx]), "%s", nm);
                    g_mod_cache_present[idx] = 1u;
                }
            }
        }
        node = G32(node + 4u);
    }
}

void skse_refresh_mod_name_cache(void) {
    pthread_mutex_lock(&g_mod_cache_lock);
    refresh_mod_cache_locked();
    pthread_mutex_unlock(&g_mod_cache_lock);
}

const char *skse_cached_mod_name(uint8_t mod_idx) {
    if (mod_idx >= 0xFFu) return NULL;
    pthread_mutex_lock(&g_mod_cache_lock);
    if (!g_mod_cache_present[mod_idx]) refresh_mod_cache_locked();
    const char *res = g_mod_cache_present[mod_idx] ? g_mod_cache_names[mod_idx] : NULL;
    pthread_mutex_unlock(&g_mod_cache_lock);
    return res;
}

int skse_cached_mod_index(const char *mod_name) {
    if (!mod_name || !mod_name[0]) return -1;
    pthread_mutex_lock(&g_mod_cache_lock);
    if (!g_mod_cache_present[0]) refresh_mod_cache_locked();
    int found = -1;
    for (int i = 0; i < 255; i++) {
        if (g_mod_cache_present[i] && strcasecmp(g_mod_cache_names[i], mod_name) == 0) {
            found = i;
            break;
        }
    }
    pthread_mutex_unlock(&g_mod_cache_lock);
    return found;
}

void skse_set_cached_mod_name_for_test(uint8_t mod_idx, const char *mod_name) {
    if (mod_idx >= 0xFFu) return;
    pthread_mutex_lock(&g_mod_cache_lock);
    if (mod_name && mod_name[0]) {
        snprintf(g_mod_cache_names[mod_idx], sizeof(g_mod_cache_names[mod_idx]), "%s", mod_name);
        g_mod_cache_present[mod_idx] = 1u;
    } else {
        g_mod_cache_names[mod_idx][0] = '\0';
        g_mod_cache_present[mod_idx] = 0u;
    }
    pthread_mutex_unlock(&g_mod_cache_lock);
}

void skse_ctx_ret_form_arr(PapyrusCtx *ctx, uint32_t form_type, const uint32_t *forms, uint32_t n) {
    uint32_t ti = skse_get_form_type_info(ctx->c, ctx->reg, form_type);
    if (!ti) ti = skse_get_form_type_info(ctx->c, ctx->reg, 0);
    if (!ti) return;
    if (n > 4096u) n = 4096u;
    if (!forms) n = 0;
    uint32_t arr = skse_vm_create_array(ctx->c, ti, n);
    if (!arr) return;
    uint32_t tmp = gmalloc(8);
    if (tmp) {
        for (uint32_t i = 0; i < n; i++) {
            P32(tmp, 0);
            P32(tmp + 4u, 0);
            if (forms[i]) skse_pack_form_typed(ctx->c, ctx->reg, tmp, forms[i], form_type);
            skse_vm_value_assign(ctx->c, arr + 0x14u + i * 8u, tmp);
            skse_vm_value_destroy(ctx->c, tmp);
        }
        gfree(tmp);
    }
    ctx_ret_array(ctx, ti | 1u, arr);
}

// VM type ids for the Papyrus classes that are not TESForm subclasses. The registry
// hands these out through the same vtable slot (+0x28) as the form types, so they go
// through skse_get_form_type_info: the engine itself asks for 0x88 at 0x00915F27 and
// for 0x89 at 0x008C7DB7.
static const uint32_t g_class_type_ids[SKSE_CLS_COUNT] = {
    0x88u,   // SKSE_CLS_ALIAS          (BGSBaseAlias)
    0x89u,   // SKSE_CLS_REFERENCEALIAS (BGSRefAlias)
};

static void ret_alias_with_packer(PapyrusCtx *ctx, uint32_t alias_ptr, int is_refalias) {
    uint32_t tmp = gmalloc(8);
    if (!tmp) return;
    P32(tmp, 0);
    P32(tmp + 4u, 0);
    if (alias_ptr && ctx->reg) {
        if (is_refalias) skse_pack_refalias(ctx->c, ctx->reg, tmp, alias_ptr);
        else             skse_pack_alias(ctx->c, ctx->reg, tmp, alias_ptr);
    }
    skse_vm_value_assign(ctx->c, ctx->res_val, tmp);
    skse_vm_value_destroy(ctx->c, tmp);
    gfree(tmp);
}

void skse_ctx_ret_alias(PapyrusCtx *ctx, uint32_t alias_ptr) {
    ret_alias_with_packer(ctx, alias_ptr, 0);
}

void skse_ctx_ret_refalias(PapyrusCtx *ctx, uint32_t alias_ptr) {
    ret_alias_with_packer(ctx, alias_ptr, 1);
}

void skse_ctx_ret_alias_arr(PapyrusCtx *ctx, uint32_t cls_idx, const uint32_t *aliases, uint32_t n) {
    uint32_t ti = (cls_idx < SKSE_CLS_COUNT)
                ? skse_get_form_type_info(ctx->c, ctx->reg, g_class_type_ids[cls_idx]) : 0u;
    if (!ti) ti = skse_get_form_type_info(ctx->c, ctx->reg, 0);
    if (!ti) return;
    if (n > 4096u) n = 4096u;
    if (!aliases) n = 0;
    uint32_t arr = skse_vm_create_array(ctx->c, ti, n);
    if (!arr) return;
    uint32_t tmp = gmalloc(8);
    if (tmp) {
        for (uint32_t i = 0; i < n; i++) {
            P32(tmp, 0);
            P32(tmp + 4u, 0);
            if (aliases[i]) {
                if (cls_idx == SKSE_CLS_REFERENCEALIAS) skse_pack_refalias(ctx->c, ctx->reg, tmp, aliases[i]);
                else                                    skse_pack_alias(ctx->c, ctx->reg, tmp, aliases[i]);
            }
            skse_vm_value_assign(ctx->c, arr + 0x14u + i * 8u, tmp);
            skse_vm_value_destroy(ctx->c, tmp);
        }
        gfree(tmp);
    }
    ctx_ret_array(ctx, ti | 1u, arr);
}

void skse_ctx_ret_int_arr(PapyrusCtx *ctx, const int32_t *vals, uint32_t n) {
    ret_scalar_array(ctx, SKSE_VM_INT, vals, vals ? n : 0u, 4);
}

void skse_ctx_ret_flt_arr(PapyrusCtx *ctx, const float *vals, uint32_t n) {
    ret_scalar_array(ctx, SKSE_VM_FLOAT, vals, vals ? n : 0u, 4);
}

void skse_ctx_ret_bool_arr(PapyrusCtx *ctx, const uint8_t *vals, uint32_t n) {
    ret_scalar_array(ctx, SKSE_VM_BOOL, vals, vals ? n : 0u, 1);
}

void skse_ctx_ret_str_arr(PapyrusCtx *ctx, const char *const *vals, uint32_t n) {
    if (!vals) n = 0;
    if (n > 4096u) n = 4096u;
    uint32_t arr = skse_vm_create_array(ctx->c, SKSE_VM_STRING, n);
    if (!arr) return;
    uint32_t tmp = gmalloc(8);
    if (tmp) {
        for (uint32_t i = 0; i < n; i++) {
            P32(tmp, SKSE_VM_STRING);
            skse_fixed_string_init(ctx->c, tmp + 4u, vals[i] ? vals[i] : "");
            skse_vm_value_assign(ctx->c, arr + 0x14u + i * 8u, tmp);
            skse_vm_value_destroy(ctx->c, tmp);
        }
        gfree(tmp);
    }
    ctx_ret_array(ctx, SKSE_VM_STRING_ARR, arr);
}

// ---- SKSE Script ----

static void fn_SKSE_GetVersion(PapyrusCtx *ctx)              { ctx_ret_int(ctx, SKSE_VERSION_MAJOR); }
static void fn_SKSE_GetVersionMinor(PapyrusCtx *ctx)         { ctx_ret_int(ctx, SKSE_VERSION_MINOR); }
static void fn_SKSE_GetVersionBeta(PapyrusCtx *ctx)          { ctx_ret_int(ctx, SKSE_VERSION_BETA); }
static void fn_SKSE_GetVersionRelease(PapyrusCtx *ctx)       { ctx_ret_int(ctx, SKSE_VERSION_RELEASE_IDX); }
static void fn_SKSE_GetPluginVersion(PapyrusCtx *ctx)        { ctx_ret_int(ctx, skse_plugin_get_version(ctx_str(ctx, 0))); }

// ---- StringUtil Script ----

static void fn_StringUtil_GetLength(PapyrusCtx *ctx) {
    const char *s = ctx_str(ctx, 0);
    ctx_ret_int(ctx, (int32_t)strlen(s));
}

static void fn_StringUtil_GetNthChar(PapyrusCtx *ctx) {
    const char *s = ctx_str(ctx, 0);
    int32_t idx = ctx_int(ctx, 1, -1);
    size_t len = strlen(s);
    if (idx < 0 || (size_t)idx >= len) { ctx_ret_str(ctx, ""); return; }
    char buf[2] = { s[idx], '\0' };
    ctx_ret_str(ctx, buf);
}

static void fn_StringUtil_IsLetter(PapyrusCtx *ctx) {
    const char *s = ctx_str(ctx, 0);
    ctx_ret_bool(ctx, s[0] && isalpha((unsigned char)s[0]));
}

static void fn_StringUtil_IsDigit(PapyrusCtx *ctx) {
    const char *s = ctx_str(ctx, 0);
    ctx_ret_bool(ctx, s[0] && isdigit((unsigned char)s[0]));
}

static void fn_StringUtil_IsPunctuation(PapyrusCtx *ctx) {
    const char *s = ctx_str(ctx, 0);
    ctx_ret_bool(ctx, s[0] && ispunct((unsigned char)s[0]));
}

static void fn_StringUtil_IsPrintable(PapyrusCtx *ctx) {
    const char *s = ctx_str(ctx, 0);
    ctx_ret_bool(ctx, s[0] && isprint((unsigned char)s[0]));
}

static void fn_StringUtil_Find(PapyrusCtx *ctx) {
    const char *hay = ctx_str(ctx, 0);
    const char *sub = ctx_str(ctx, 1);
    int32_t start = ctx_int(ctx, 2, 0);
    size_t hlen = strlen(hay), slen = strlen(sub);
    if (start < 0 || (size_t)start > hlen || slen == 0 || slen > hlen - (size_t)start) {
        ctx_ret_int(ctx, -1);
        return;
    }
    for (size_t i = (size_t)start; i + slen <= hlen; i++) {
        if (strncasecmp(hay + i, sub, slen) == 0) {
            ctx_ret_int(ctx, (int32_t)i);
            return;
        }
    }
    ctx_ret_int(ctx, -1);
}

static void fn_StringUtil_Substring(PapyrusCtx *ctx) {
    const char *s = ctx_str(ctx, 0);
    int32_t start = ctx_int(ctx, 1, 0);
    int32_t len = ctx_int(ctx, 2, 0);
    size_t slen = strlen(s);
    if (start < 0) start = 0;
    if ((size_t)start >= slen) { ctx_ret_str(ctx, ""); return; }
    size_t avail = slen - (size_t)start;
    size_t take = (len <= 0 || (size_t)len > avail) ? avail : (size_t)len;
    char *buf = malloc(take + 1);
    if (!buf) { ctx_ret_str(ctx, ""); return; }
    memcpy(buf, s + start, take);
    buf[take] = '\0';
    ctx_ret_str(ctx, buf);
    free(buf);
}

static void fn_StringUtil_AsOrd(PapyrusCtx *ctx) {
    const char *s = ctx_str(ctx, 0);
    ctx_ret_int(ctx, s[0] ? (int32_t)(unsigned char)s[0] : 0);
}

static void fn_StringUtil_AsChar(PapyrusCtx *ctx) {
    int32_t c = ctx_int(ctx, 0, 0);
    char buf[2] = { (c > 0 && c <= 255) ? (char)c : '\0', '\0' };
    ctx_ret_str(ctx, buf);
}

static void fn_StringUtil_Split(PapyrusCtx *ctx) {
    const char *text = ctx_str(ctx, 0);
    const char *delim = ctx_str(ctx, 1);
    if (!delim[0]) delim = ",";
    size_t dlen = strlen(delim);
    size_t count = 1;
    for (const char *p = text; *p; p++) {
        if (strncasecmp(p, delim, dlen) == 0) { count++; p += dlen - 1; }
    }
    uint32_t arr = skse_vm_create_array(ctx->c, SKSE_VM_STRING, (uint32_t)count);
    if (!arr) return;
    const char *seg = text;
    size_t idx = 0;
    uint32_t tmp = gmalloc(8);
    if (tmp) {
        const char *p = text;
        while (*p && idx < count) {
            if (strncasecmp(p, delim, dlen) == 0) {
                size_t l = (size_t)(p - seg);
                char *part = malloc(l + 1);
                if (part) { memcpy(part, seg, l); part[l] = '\0'; }
                P32(tmp, SKSE_VM_STRING);
                skse_fixed_string_init(ctx->c, tmp + 4u, part ? part : "");
                skse_vm_value_assign(ctx->c, arr + 0x14u + (uint32_t)(idx * 8), tmp);
                skse_vm_value_destroy(ctx->c, tmp);
                free(part);
                idx++;
                p += dlen;
                seg = p;
                continue;
            }
            p++;
        }
        if (idx < count) {
            P32(tmp, SKSE_VM_STRING);
            skse_fixed_string_init(ctx->c, tmp + 4u, seg);
            skse_vm_value_assign(ctx->c, arr + 0x14u + (uint32_t)(idx * 8), tmp);
            skse_vm_value_destroy(ctx->c, tmp);
        }
        gfree(tmp);
    }
    ctx_ret_array(ctx, SKSE_VM_STRING_ARR, arr);
}

// ---- Math Script ----

static void fn_Math_LeftShift(PapyrusCtx *ctx) {
    int32_t v = ctx_int(ctx, 0, 0), s = ctx_int(ctx, 1, 0);
    ctx_ret_int(ctx, (s >= 0 && s < 32) ? (int32_t)((uint32_t)v << s) : 0);
}
static void fn_Math_RightShift(PapyrusCtx *ctx) {
    int32_t v = ctx_int(ctx, 0, 0), s = ctx_int(ctx, 1, 0);
    ctx_ret_int(ctx, (s >= 0 && s < 32) ? (v >> s) : 0);
}
static void fn_Math_LogicalAnd(PapyrusCtx *ctx) { ctx_ret_int(ctx, ctx_int(ctx, 0, 0) & ctx_int(ctx, 1, 0)); }
static void fn_Math_LogicalOr(PapyrusCtx *ctx)  { ctx_ret_int(ctx, ctx_int(ctx, 0, 0) | ctx_int(ctx, 1, 0)); }
static void fn_Math_LogicalXor(PapyrusCtx *ctx) { ctx_ret_int(ctx, ctx_int(ctx, 0, 0) ^ ctx_int(ctx, 1, 0)); }
static void fn_Math_LogicalNot(PapyrusCtx *ctx) { ctx_ret_int(ctx, ~ctx_int(ctx, 0, 0)); }

// ---- Utility Script (INIs + Array creation/resize) ----

static int read_ini_value(const char *setting, char *out, size_t cap) {
    if (!setting || !setting[0] || !out || !cap) return 0;
    out[0] = '\0';
    const char *colon = strchr(setting, ':');
    if (!colon) return 0;
    size_t key_len = (size_t)(colon - setting);
    char key[128], sec[128];
    if (key_len >= sizeof(key)) key_len = sizeof(key) - 1;
    memcpy(key, setting, key_len);
    key[key_len] = '\0';
    snprintf(sec, sizeof(sec), "%s", colon + 1);

    const char *user_dir = getenv("SKYRIM_USER_DIR");
    if (!user_dir || !user_dir[0]) user_dir = getenv("FNV_USER_DIR");
    const char *root = getenv("SKYRIM_ROOT");
    if (!root || !root[0]) root = getenv("FNV_ROOT");
    const char *names[2] = { "My Games/Skyrim/Skyrim.ini", "My Games/Skyrim/SkyrimPrefs.ini" };

    for (int fidx = 0; fidx < 2; fidx++) {
        char path[1024];
        if (user_dir && user_dir[0]) {
            snprintf(path, sizeof(path), "%s/%s", user_dir, names[fidx]);
        } else if (root && root[0]) {
            snprintf(path, sizeof(path), "%s/UserDocuments/%s", root, names[fidx]);
        } else {
            continue;
        }
        FILE *f = fopen(path, "r");
        if (!f) continue;
        char line[1024], cur_sec[128] = "";
        int found = 0;
        while (fgets(line, sizeof(line), f)) {
            char *s = line;
            while (*s == ' ' || *s == '\t') s++;
            if (*s == '[') {
                char *e = strchr(s, ']');
                if (e) { *e = '\0'; snprintf(cur_sec, sizeof(cur_sec), "%s", s + 1); }
                continue;
            }
            if (strcasecmp(cur_sec, sec) != 0) continue;
            char *eq = strchr(s, '=');
            if (!eq) continue;
            *eq = '\0';
            char *t = eq - 1;
            while (t >= s && (*t == ' ' || *t == '\t')) *t-- = '\0';
            if (strcasecmp(s, key) != 0) continue;
            char *v = eq + 1;
            v[strcspn(v, "\r\n")] = '\0';
            while (*v == ' ' || *v == '\t') v++;
            snprintf(out, cap, "%s", v);
            found = 1;
            break;
        }
        fclose(f);
        if (found) return 1;
    }
    return 0;
}

static uint32_t find_live_ini_setting(const char *setting_name) {
    if (!MEM || !setting_name || !setting_name[0]) return 0;
    const uint32_t ptrs[2] = { TESV_INISETTINGCOLL_PTR, TESV_INIPREFCOLL_PTR };
    for (int i = 0; i < 2; i++) {
        uint32_t col = G32(ptrs[i]);
        if (col <= 0x10000u || col >= 0xF0000000u) continue;
        uint32_t node = col + TESV_INICOLL_LIST_OFF;
        for (int hops = 0; hops < 8192 && node > 0x10000u && node < 0xF0000000u; hops++) {
            uint32_t item = G32(node + 0u);
            if (item > 0x10000u && item < 0xF0000000u) {
                uint32_t name_va = G32(item + 8u);
                if (name_va > 0x10000u && name_va < 0xF0000000u) {
                    const char *nm = GSTR(name_va);
                    if (nm && strcasecmp(nm, setting_name) == 0) {
                        return item;
                    }
                }
            }
            node = G32(node + 4u);
        }
    }
    return 0;
}

static void fn_Utility_GetINIFloat(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_ini_setting(name);
    if (s) {
        char pfx = (char)tolower((unsigned char)name[0]);
        if (pfx == 'f') {
            float f = 0.0f;
            uint32_t raw = G32(s + 4u);
            memcpy(&f, &raw, 4);
            ctx_ret_float(ctx, f);
            return;
        }
        if (pfx == 'i' || pfx == 'u') {
            ctx_ret_float(ctx, (float)(int32_t)G32(s + 4u));
            return;
        }
        if (pfx == 'b') {
            ctx_ret_float(ctx, MEM[s + 4u] ? 1.0f : 0.0f);
            return;
        }
    }
    char buf[256];
    ctx_ret_float(ctx, read_ini_value(name, buf, sizeof(buf)) ? strtof(buf, NULL) : 0.0f);
}
static void fn_Utility_GetINIInt(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_ini_setting(name);
    if (s) {
        char pfx = (char)tolower((unsigned char)name[0]);
        if (pfx == 'i' || pfx == 'u' || pfx == 'c' || pfx == 'h') {
            ctx_ret_int(ctx, (int32_t)G32(s + 4u));
            return;
        }
        if (pfx == 'b') {
            ctx_ret_int(ctx, MEM[s + 4u] ? 1 : 0);
            return;
        }
        if (pfx == 'f') {
            float f = 0.0f;
            uint32_t raw = G32(s + 4u);
            memcpy(&f, &raw, 4);
            ctx_ret_int(ctx, (int32_t)f);
            return;
        }
    }
    char buf[256];
    ctx_ret_int(ctx, read_ini_value(name, buf, sizeof(buf)) ? (int32_t)strtol(buf, NULL, 0) : 0);
}
static void fn_Utility_GetINIBool(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_ini_setting(name);
    if (s) {
        char pfx = (char)tolower((unsigned char)name[0]);
        ctx_ret_bool(ctx, (pfx == 'b') ? (MEM[s + 4u] != 0) : (G32(s + 4u) != 0));
        return;
    }
    char buf[256];
    if (!read_ini_value(name, buf, sizeof(buf))) { ctx_ret_bool(ctx, 0); return; }
    ctx_ret_bool(ctx, strtol(buf, NULL, 0) != 0 || strcasecmp(buf, "true") == 0);
}
static void fn_Utility_GetINIString(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_ini_setting(name);
    if (s && tolower((unsigned char)name[0]) == 's') {
        uint32_t p = G32(s + 4u);
        ctx_ret_str(ctx, (p > 0x10000u && p < 0xF0000000u) ? GSTR(p) : "");
        return;
    }
    char buf[256];
    ctx_ret_str(ctx, read_ini_value(name, buf, sizeof(buf)) ? buf : "");
}

static void create_typed_array(PapyrusCtx *ctx, uint32_t elem_type, uint32_t arr_type, uint32_t fill_data, int32_t size) {
    if (size < 0) size = 0;
    if (size > 4096) size = 4096;
    uint32_t arr = skse_vm_create_array(ctx->c, elem_type, (uint32_t)size);
    if (!arr) return;
    if (size > 0 && fill_data) {
        uint32_t tmp = gmalloc(8);
        if (tmp) {
            for (int32_t i = 0; i < size; i++) {
                P32(tmp, elem_type);
                P32(tmp + 4u, fill_data);
                skse_vm_value_assign(ctx->c, arr + 0x14u + (uint32_t)(i * 8), tmp);
                skse_vm_value_destroy(ctx->c, tmp);
            }
            gfree(tmp);
        }
    }
    ctx_ret_array(ctx, arr_type, arr);
}

static void fn_Utility_CreateFloatArray(PapyrusCtx *ctx) {
    int32_t size = ctx_int(ctx, 0, 0);
    float f = ctx_float(ctx, 1, 0.0f);
    uint32_t bits = 0; memcpy(&bits, &f, 4);
    create_typed_array(ctx, SKSE_VM_FLOAT, SKSE_VM_FLOAT_ARR, bits, size);
}
static void fn_Utility_CreateIntArray(PapyrusCtx *ctx) {
    int32_t size = ctx_int(ctx, 0, 0), fill = ctx_int(ctx, 1, 0);
    create_typed_array(ctx, SKSE_VM_INT, SKSE_VM_INT_ARR, (uint32_t)fill, size);
}
static void fn_Utility_CreateBoolArray(PapyrusCtx *ctx) {
    int32_t size = ctx_int(ctx, 0, 0), fill = ctx_bool(ctx, 1, 0);
    create_typed_array(ctx, SKSE_VM_BOOL, SKSE_VM_BOOL_ARR, fill ? 1u : 0u, size);
}
static void fn_Utility_CreateStringArray(PapyrusCtx *ctx) {
    int32_t size = ctx_int(ctx, 0, 0);
    const char *fill = ctx_str(ctx, 1);
    if (size < 0) size = 0;
    if (size > 4096) size = 4096;
    uint32_t arr = skse_vm_create_array(ctx->c, SKSE_VM_STRING, (uint32_t)size);
    if (!arr) return;
    if (size > 0 && fill && fill[0]) {
        uint32_t tmp = gmalloc(8);
        if (tmp) {
            P32(tmp, SKSE_VM_STRING);
            skse_fixed_string_init(ctx->c, tmp + 4u, fill);
            for (int32_t i = 0; i < size; i++) {
                skse_vm_value_assign(ctx->c, arr + 0x14u + (uint32_t)(i * 8), tmp);
            }
            skse_vm_value_destroy(ctx->c, tmp);
            gfree(tmp);
        }
    }
    ctx_ret_array(ctx, SKSE_VM_STRING_ARR, arr);
}
static void fn_Utility_CreateFormArray(PapyrusCtx *ctx) {
    int32_t size = ctx_int(ctx, 0, 0);
    uint32_t fill_form = ctx_form(ctx, 1);
    uint32_t ti = skse_get_form_type_info(ctx->c, ctx->reg, 0);
    if (!ti) return;
    if (size < 0) size = 0;
    if (size > 4096) size = 4096;
    uint32_t arr = skse_vm_create_array(ctx->c, ti, (uint32_t)size);
    if (!arr) return;
    if (size > 0 && fill_form) {
        uint32_t tmp = gmalloc(8);
        if (tmp) {
            skse_pack_form(ctx->c, ctx->reg, tmp, fill_form);
            for (int32_t i = 0; i < size; i++) {
                skse_vm_value_assign(ctx->c, arr + 0x14u + (uint32_t)(i * 8), tmp);
            }
            skse_vm_value_destroy(ctx->c, tmp);
            gfree(tmp);
        }
    }
    ctx_ret_array(ctx, ti | 1u, arr);
}

static void resize_typed_array(PapyrusCtx *ctx, uint32_t default_type) {
    uint32_t src_v = ctx_raw_arg(ctx, 0);
    int32_t new_size = ctx_int(ctx, 1, 0);
    uint32_t fill_v = ctx_raw_arg(ctx, 2);
    if (new_size < 0) new_size = 0;
    if (new_size > 4096) new_size = 4096;
    uint32_t src_arr = src_v ? G32(src_v + 4u) : 0;
    uint32_t src_arr_type = src_v ? G32(src_v + 0u) : default_type;
    uint32_t elem_type = (src_arr_type >= 0x10u) ? (src_arr_type & ~1u)
                       : (src_arr_type >= 0x0bu ? src_arr_type - 10u : default_type - 10u);
    uint32_t dst_arr = skse_vm_create_array(ctx->c, elem_type, (uint32_t)new_size);
    if (!dst_arr) return;
    uint32_t copy_n = 0;
    if (src_arr) {
        uint32_t old_len = G32(src_arr + 0x08u);
        copy_n = old_len < (uint32_t)new_size ? old_len : (uint32_t)new_size;
        for (uint32_t i = 0; i < copy_n; i++) {
            skse_vm_value_assign(ctx->c, dst_arr + 0x14u + i * 8u, src_arr + 0x14u + i * 8u);
        }
    }
    if (fill_v && (uint32_t)new_size > copy_n) {
        for (uint32_t i = copy_n; i < (uint32_t)new_size; i++) {
            skse_vm_value_assign(ctx->c, dst_arr + 0x14u + i * 8u, fill_v);
        }
    }
    ctx_ret_array(ctx, src_arr_type, dst_arr);
}
static void fn_Utility_ResizeFloatArray(PapyrusCtx *ctx)  { resize_typed_array(ctx, SKSE_VM_FLOAT_ARR); }
static void fn_Utility_ResizeIntArray(PapyrusCtx *ctx)    { resize_typed_array(ctx, SKSE_VM_INT_ARR); }
static void fn_Utility_ResizeBoolArray(PapyrusCtx *ctx)   { resize_typed_array(ctx, SKSE_VM_BOOL_ARR); }
static void fn_Utility_ResizeStringArray(PapyrusCtx *ctx) { resize_typed_array(ctx, SKSE_VM_STRING_ARR); }
static void fn_Utility_ResizeFormArray(PapyrusCtx *ctx)   { resize_typed_array(ctx, SKSE_VM_VAR_ARR); }

// ---- Game Script ----

static uint32_t find_loaded_mod_by_index(int32_t target_idx) {
    uint32_t dh = G32(TESV_DATAHANDLER_PTR);
    if (!dh || target_idx < 0) return 0;
    uint32_t node = dh + 0x694u;
    int32_t loaded = 0;
    int guard = 0;
    while (node && guard++ < 512) {
        uint32_t mod_info = G32(node + 0u);
        if (mod_info && MEM[mod_info + 0x40Cu] != 0xFFu) {
            if (loaded == target_idx) return mod_info;
            loaded++;
        }
        node = G32(node + 4u);
    }
    return 0;
}

static void fn_Game_GetModCount(PapyrusCtx *ctx) {
    uint32_t dh = G32(TESV_DATAHANDLER_PTR);
    int32_t count = 0;
    if (dh) {
        uint32_t node = dh + 0x694u;
        int guard = 0;
        while (node && guard++ < 512) {
            uint32_t mod_info = G32(node + 0u);
            if (mod_info && MEM[mod_info + 0x40Cu] != 0xFFu) count++;
            node = G32(node + 4u);
        }
    }
    ctx_ret_int(ctx, count);
}

static void fn_Game_GetModName(PapyrusCtx *ctx) {
    uint32_t m = find_loaded_mod_by_index(ctx_int(ctx, 0, -1));
    ctx_ret_str(ctx, m ? GSTR(m + 0x20u) : "");
}

static void fn_Game_GetModByName(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t dh = G32(TESV_DATAHANDLER_PTR);
    if (!dh || !name[0]) { ctx_ret_int(ctx, 255); return; }
    uint32_t node = dh + 0x694u;
    int guard = 0;
    while (node && guard++ < 512) {
        uint32_t mod_info = G32(node + 0u);
        if (mod_info && MEM[mod_info + 0x40Cu] != 0xFFu) {
            if (strcasecmp(GSTR(mod_info + 0x20u), name) == 0) {
                ctx_ret_int(ctx, (int32_t)MEM[mod_info + 0x40Cu]);
                return;
            }
        }
        node = G32(node + 4u);
    }
    ctx_ret_int(ctx, 255);
}

static void fn_Game_GetModAuthor(PapyrusCtx *ctx) {
    uint32_t m = find_loaded_mod_by_index(ctx_int(ctx, 0, -1));
    uint32_t ptr = m ? G32(m + 0x410u) : 0u;
    ctx_ret_str(ctx, skse_valid_ptr(ptr) ? GSTR(ptr) : "");
}
static void fn_Game_GetModDescription(PapyrusCtx *ctx) {
    uint32_t m = find_loaded_mod_by_index(ctx_int(ctx, 0, -1));
    uint32_t ptr = m ? G32(m + 0x418u) : 0u;
    ctx_ret_str(ctx, skse_valid_ptr(ptr) ? GSTR(ptr) : "");
}
static void fn_Game_GetModDepCount(PapyrusCtx *ctx) {
    uint32_t m = find_loaded_mod_by_index(ctx_int(ctx, 0, -1));
    uint32_t cnt = m ? G32(m + 0x3FCu) : 0u;
    ctx_ret_int(ctx, cnt <= 255u ? (int32_t)cnt : 0);
}
static void fn_Game_GetNthModDep(PapyrusCtx *ctx) {
    uint32_t m = find_loaded_mod_by_index(ctx_int(ctx, 0, -1));
    int32_t n = ctx_int(ctx, 1, -1);
    if (!m || n < 0) { ctx_ret_int(ctx, 255); return; }
    uint32_t cnt = G32(m + 0x3FCu);
    uint32_t ptrs = G32(m + 0x400u);
    if ((uint32_t)n >= cnt || !skse_valid_ptr(ptrs)) { ctx_ret_int(ctx, 255); return; }
    uint32_t master = G32(ptrs + (uint32_t)n * 4u);
    ctx_ret_int(ctx, skse_valid_ptr(master) ? (int32_t)MEM[master + 0x40Cu] : 255);
}

static void fn_Game_GetFormEx(PapyrusCtx *ctx) {
    uint32_t fid = (uint32_t)ctx_int(ctx, 0, 0);
    ctx_ret_form(ctx, skse_lookup_form_by_id(ctx->c, fid));
}

static uint32_t find_live_game_setting(const char *name) {
    if (!MEM || !name || !name[0]) return 0;
    uint32_t gsc = G32(TESV_GAMESETTINGCOLL_PTR);
    if (gsc <= 0x10000u || gsc >= 0xF0000000u) return 0;
    uint32_t nbuckets = G32(gsc + 0x110u);
    uint32_t buckets = G32(gsc + 0x114u);
    if (nbuckets == 0 || nbuckets > 8192u || buckets <= 0x10000u || buckets >= 0xF0000000u) return 0;
    for (uint32_t b = 0; b < nbuckets; b++) {
        uint32_t node = G32(buckets + b * 4u);
        for (int hops = 0; hops < 64 && node > 0x10000u && node < 0xF0000000u; hops++) {
            uint32_t key_va = G32(node + 4u);
            uint32_t val_va = G32(node + 8u);
            if (key_va > 0x10000u && key_va < 0xF0000000u && val_va > 0x10000u && val_va < 0xF0000000u) {
                const char *k = GSTR(key_va);
                if (k && strcasecmp(k, name) == 0) return val_va;
            }
            node = G32(node + 0u);
        }
    }
    return 0;
}

static void fn_Game_GetGameSettingFloat(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_game_setting(name);
    if (!s || tolower((unsigned char)name[0]) != 'f') { ctx_ret_float(ctx, -1.0f); return; }
    float f = 0.0f;
    uint32_t raw = G32(s + 4u);
    memcpy(&f, &raw, 4);
    ctx_ret_float(ctx, f);
}
static void fn_Game_GetGameSettingInt(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_game_setting(name);
    char p = (char)tolower((unsigned char)name[0]);
    if (!s) { ctx_ret_int(ctx, -1); return; }
    if (p == 'i' || p == 'u') ctx_ret_int(ctx, (int32_t)G32(s + 4u));
    else if (p == 'b') ctx_ret_int(ctx, MEM[s + 4u] ? 1 : 0);
    else ctx_ret_int(ctx, -1);
}
static void fn_Game_GetGameSettingString(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_game_setting(name);
    if (!s || tolower((unsigned char)name[0]) != 's') { ctx_ret_str(ctx, ""); return; }
    uint32_t p = G32(s + 4u);
    ctx_ret_str(ctx, (p > 0x10000u && p < 0xF0000000u) ? GSTR(p) : "");
}
static void fn_Game_SetGameSettingFloat(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_game_setting(name);
    if (s && tolower((unsigned char)name[0]) == 'f') {
        float v = ctx_float(ctx, 1, 0.0f);
        uint32_t bits = 0; memcpy(&bits, &v, 4);
        P32(s + 4u, bits);
    }
}
static void fn_Game_SetGameSettingInt(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_game_setting(name);
    char p = (char)tolower((unsigned char)name[0]);
    if (s && (p == 'i' || p == 'u')) P32(s + 4u, (uint32_t)ctx_int(ctx, 1, 0));
}
static void fn_Game_SetGameSettingBool(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_game_setting(name);
    if (s && tolower((unsigned char)name[0]) == 'b') P32(s + 4u, ctx_bool(ctx, 1, 0) ? 1u : 0u);
}
static void fn_Game_SetGameSettingString(PapyrusCtx *ctx) {
    const char *name = ctx_str(ctx, 0);
    uint32_t s = find_live_game_setting(name);
    if (s && tolower((unsigned char)name[0]) == 's') P32(s + 4u, skse_guest_cstr(ctx_str(ctx, 1)));
}

static void fn_Game_GetCameraState(PapyrusCtx *ctx) {
    uint32_t cam = G32(TESV_PLAYERCAMERA_PTR);
    uint32_t st = skse_valid_ptr(cam) ? G32(cam + 0x20u) : 0u;
    ctx_ret_int(ctx, skse_valid_ptr(st) ? (int32_t)G32(st + 0x0Cu) : -1);
}
static void fn_Game_GetPlayerMoveCtrl(PapyrusCtx *ctx)  { ctx_ret_bool(ctx, 1); }
static void fn_Game_GetPerkPoints(PapyrusCtx *ctx) {
    uint32_t p = G32(TESV_PLAYER_PTR);
    ctx_ret_int(ctx, p ? (int32_t)MEM[p + 0x6E1u] : 0);
}
static void fn_Game_SetPerkPoints(PapyrusCtx *ctx) {
    uint32_t p = G32(TESV_PLAYER_PTR);
    int32_t pts = ctx_int(ctx, 0, 0);
    if (p && pts >= 0 && pts <= 255) MEM[p + 0x6E1u] = (uint8_t)pts;
}
static void fn_Game_ModPerkPoints(PapyrusCtx *ctx) {
    uint32_t p = G32(TESV_PLAYER_PTR);
    int32_t delta = ctx_int(ctx, 0, 0);
    if (p) {
        int32_t cur = (int32_t)MEM[p + 0x6E1u] + delta;
        if (cur < 0) cur = 0;
        if (cur > 255) cur = 255;
        MEM[p + 0x6E1u] = (uint8_t)cur;
    }
}
static uint32_t player_skills_data_ptr(void) {
    uint32_t p = G32(TESV_PLAYER_PTR);
    if (!skse_valid_ptr(p)) return 0;
    uint32_t skills = G32(p + 0x614u); // PlayerCharacter::skills (0x00733256)
    if (!skse_valid_ptr(skills)) return 0;
    uint32_t data = G32(skills);       // PlayerSkills::data (0x007602DB / 0x0076046D)
    return skse_valid_ptr(data) ? data : 0;
}
static void fn_Game_GetPlayerXP(PapyrusCtx *ctx) {
    uint32_t data = player_skills_data_ptr();
    float xp = 0.0f;
    if (data) {
        uint32_t bits = G32(data);
        memcpy(&xp, &bits, 4);
    }
    ctx_ret_float(ctx, xp);
}
static void fn_Game_SetPlayerXP(PapyrusCtx *ctx) {
    float xp = ctx_float(ctx, 0, 0.0f);
    uint32_t data = player_skills_data_ptr();
    if (data) {
        uint32_t bits = 0;
        memcpy(&bits, &xp, 4);
        P32(data, bits);
    }
}
static void fn_Game_GetXPForLevel(PapyrusCtx *ctx)    {
    int32_t lvl = ctx_int(ctx, 0, 1);
    ctx_ret_float(ctx, (float)(lvl * 25 + 50));
}
static int tarray_contains_ptr(uint32_t data, uint32_t cnt, uint32_t max_cnt, uint32_t needle) {
    if (!skse_valid_ptr(data) || cnt == 0 || cnt > max_cnt) return 0;
    for (uint32_t i = 0; i < cnt; i++) {
        if (G32(data + i * 4u) == needle) return 1;
    }
    return 0;
}

static void fn_Game_IsFavorited(PapyrusCtx *ctx) {
    uint32_t form = ctx_form(ctx, 0);
    if (!skse_valid_ptr(form)) { ctx_ret_bool(ctx, 0); return; }
    uint32_t mf = G32(TESV_MAGICFAVORITES_PTR);
    if (skse_valid_ptr(mf)) {
        if (tarray_contains_ptr(G32(mf + 0x08u), G32(mf + 0x10u), 4096u, form) ||
            tarray_contains_ptr(G32(mf + 0x14u), G32(mf + 0x1Cu), 64u, form)) {
            ctx_ret_bool(ctx, 1);
            return;
        }
    }
    uint32_t player = G32(TESV_PLAYER_PTR);
    if (skse_valid_ptr(player)) {
        uint32_t cc_t = 0x15u;
        uint32_t cc = skse_call_thiscall(ctx->c, 0x0040A8A0u, player + 0x48u, 1, &cc_t);
        uint32_t data = skse_valid_ptr(cc) ? G32(cc + 0x08u) : 0u;
        uint32_t node = skse_valid_ptr(data) ? G32(data) : 0u;
        for (int guard = 0; skse_valid_ptr(node) && guard < 4096; guard++, node = G32(node + 4u)) {
            uint32_t entry = G32(node);
            if (!skse_valid_ptr(entry) || G32(entry) != form) continue;
            uint32_t ln = G32(entry + 4u);
            for (int g2 = 0; skse_valid_ptr(ln) && g2 < 256; g2++, ln = G32(ln + 4u)) {
                uint32_t bl = G32(ln);
                if (!skse_valid_ptr(bl)) continue;
                uint32_t hk_t = 0x4Au; // ExtraHotkey
                uint32_t ex = skse_call_thiscall(ctx->c, 0x0040A8A0u, bl, 1, &hk_t);
                if (skse_valid_ptr(ex) && MEM[ex + 0x08u] != 0xFFu) {
                    ctx_ret_bool(ctx, 1);
                    return;
                }
            }
        }
    }
    ctx_ret_bool(ctx, 0);
}

// ---- Input Script ----

static const struct {
    const char *name;
    int gamepad;
    int keyboard;
} g_input_kmap[] = {
    { "Jump",               279, 57  },
    { "Activate",           276, 18  },
    { "Ready Weapon",       278, 19  },
    { "Sneak",              272, 29  },
    { "Sprint",             274, 56  },
    { "Favorites",          266, 16  },
    { "Wait",               271, 20  },
    { "Journal",            270, 36  },
    { "Toggle POV",         273, 33  },
    { "Left Attack/Block",  274, 201 },
    { "Right Attack/Block", 275, 209 },
    { "Accept",             276, 28  },
    { "Cancel",             277, 15  },
    { "XButton",            278, 19  },
    { "YButton",            279, 57  },
    { "PageUp",             274, 201 },
    { "PageDown",           275, 209 },
    { "Tween Menu",         277, 15  },
};

static void fn_Input_IsKeyPressed(PapyrusCtx *ctx) {
    int32_t k = ctx_int(ctx, 0, -1);
    ctx_ret_bool(ctx, (k >= 0 && k < 256) ? (g_skse_held_keys[k] != 0) : 0);
}
static void fn_Input_TapKey(PapyrusCtx *ctx) {
    int32_t k = ctx_int(ctx, 0, -1);
    if (k >= 0 && k < 256) {
        g_skse_held_keys[k] = 1;
        skse_events_dispatch_key(ctx->c, (uint32_t)k, 1, 0.0f);
        g_skse_held_keys[k] = 0;
        skse_events_dispatch_key(ctx->c, (uint32_t)k, 0, 0.0f);
    }
}
static void fn_Input_HoldKey(PapyrusCtx *ctx) {
    int32_t k = ctx_int(ctx, 0, -1);
    if (k >= 0 && k < 256) g_skse_held_keys[k] = 1;
}
static void fn_Input_ReleaseKey(PapyrusCtx *ctx) {
    int32_t k = ctx_int(ctx, 0, -1);
    if (k >= 0 && k < 256) g_skse_held_keys[k] = 0;
}
static void fn_Input_GetNumKeysPressed(PapyrusCtx *ctx) {
    int32_t cnt = 0;
    for (int i = 0; i < 256; i++) if (g_skse_held_keys[i]) cnt++;
    ctx_ret_int(ctx, cnt);
}
static void fn_Input_GetNthKeyPressed(PapyrusCtx *ctx) {
    int32_t n = ctx_int(ctx, 0, -1);
    if (n < 0) { ctx_ret_int(ctx, -1); return; }
    int32_t seen = 0;
    for (int i = 0; i < 256; i++) {
        if (g_skse_held_keys[i]) {
            if (seen == n) { ctx_ret_int(ctx, i); return; }
            seen++;
        }
    }
    ctx_ret_int(ctx, -1);
}
static void fn_Input_GetMappedKey(PapyrusCtx *ctx) {
    const char *ctrl = ctx_str(ctx, 0);
    int32_t dev_type = ctx_int(ctx, 1, -1);
    int32_t res = -1;
    if (ctrl && ctrl[0]) {
        for (size_t i = 0; i < sizeof(g_input_kmap) / sizeof(g_input_kmap[0]); i++) {
            if (strcasecmp(ctrl, g_input_kmap[i].name) == 0) {
                res = (dev_type == 2) ? g_input_kmap[i].gamepad : g_input_kmap[i].keyboard;
                break;
            }
        }
    }
    ctx_ret_int(ctx, res);
}
static void fn_Input_GetMappedCtrl(PapyrusCtx *ctx) {
    int32_t keycode = ctx_int(ctx, 0, -1);
    const char *res = "";
    if (keycode >= 0) {
        for (size_t i = 0; i < sizeof(g_input_kmap) / sizeof(g_input_kmap[0]); i++) {
            if (g_input_kmap[i].keyboard == keycode || g_input_kmap[i].gamepad == keycode) {
                res = g_input_kmap[i].name;
                break;
            }
        }
    }
    ctx_ret_str(ctx, res);
}

// ---- UI Script ----

static void fn_UI_IsMenuOpen(PapyrusCtx *ctx) {
    ctx_ret_bool(ctx, skse_is_menu_open(ctx->c, ctx_str(ctx, 0)));
}
static void fn_UI_IsTextInputEnabled(PapyrusCtx *ctx) {
    uint32_t im = G32(TESV_INPUTMANAGER_PTR);
    ctx_ret_bool(ctx, im ? (MEM[im + 0x98u] > 0) : 0);
}

static void fn_UI_GetInt(PapyrusCtx *ctx) {
    const char *menu = ctx_str(ctx, 0), *path = ctx_str(ctx, 1);
    uint32_t movie = skse_get_movie_view(ctx->c, menu);
    uint32_t tmp = movie ? gmalloc(16) : 0;
    int32_t res = 0;
    if (movie && tmp && skse_gfx_get_var(ctx->c, movie, path, tmp)) {
        res = (int32_t)skse_gfx_val_number(tmp);
        skse_gfx_release_val(ctx->c, tmp);
    }
    if (tmp) gfree(tmp);
    ctx_ret_int(ctx, res);
}

static void fn_UI_GetFloat(PapyrusCtx *ctx) {
    const char *menu = ctx_str(ctx, 0), *path = ctx_str(ctx, 1);
    uint32_t movie = skse_get_movie_view(ctx->c, menu);
    uint32_t tmp = movie ? gmalloc(16) : 0;
    float res = 0.0f;
    if (movie && tmp && skse_gfx_get_var(ctx->c, movie, path, tmp)) {
        res = (float)skse_gfx_val_number(tmp);
        skse_gfx_release_val(ctx->c, tmp);
    }
    if (tmp) gfree(tmp);
    ctx_ret_float(ctx, res);
}

static void fn_UI_GetBool(PapyrusCtx *ctx) {
    const char *menu = ctx_str(ctx, 0), *path = ctx_str(ctx, 1);
    uint32_t movie = skse_get_movie_view(ctx->c, menu);
    uint32_t tmp = movie ? gmalloc(16) : 0;
    int res = 0;
    if (movie && tmp && skse_gfx_get_var(ctx->c, movie, path, tmp)) {
        res = skse_gfx_val_bool(tmp);
        skse_gfx_release_val(ctx->c, tmp);
    }
    if (tmp) gfree(tmp);
    ctx_ret_bool(ctx, res);
}

static void fn_UI_GetString(PapyrusCtx *ctx) {
    const char *menu = ctx_str(ctx, 0), *path = ctx_str(ctx, 1);
    uint32_t movie = skse_get_movie_view(ctx->c, menu);
    uint32_t tmp = movie ? gmalloc(16) : 0;
    if (movie && tmp && skse_gfx_get_var(ctx->c, movie, path, tmp)) {
        ctx_ret_str(ctx, skse_gfx_val_string(tmp));
        skse_gfx_release_val(ctx->c, tmp);
    } else {
        ctx_ret_str(ctx, "");
    }
    if (tmp) gfree(tmp);
}

static void fn_UI_SetNumberLike(PapyrusCtx *ctx, int kind) {
    const char *menu = ctx_str(ctx, 0), *path = ctx_str(ctx, 1);
    uint32_t movie = skse_get_movie_view(ctx->c, menu);
    if (!movie) return;
    uint32_t tmp = gmalloc(16);
    if (!tmp) return;
    memset(MEM + tmp, 0, 16);
    if (kind == SKSE_VM_BOOL) skse_gfx_set_bool(ctx->c, tmp, ctx_bool(ctx, 2, 0));
    else if (kind == SKSE_VM_INT) skse_gfx_set_number(ctx->c, tmp, (double)ctx_int(ctx, 2, 0));
    else if (kind == SKSE_VM_FLOAT) skse_gfx_set_number(ctx->c, tmp, (double)ctx_float(ctx, 2, 0.0f));
    else if (kind == SKSE_VM_STRING) skse_gfx_set_string(ctx->c, movie, tmp, ctx_str(ctx, 2));
    skse_gfx_set_var(ctx->c, movie, path, tmp);
    skse_gfx_release_val(ctx->c, tmp);
    gfree(tmp);
}

static void fn_UI_SetInt(PapyrusCtx *ctx)    { fn_UI_SetNumberLike(ctx, SKSE_VM_INT); }
static void fn_UI_SetFloat(PapyrusCtx *ctx)  { fn_UI_SetNumberLike(ctx, SKSE_VM_FLOAT); }
static void fn_UI_SetBool(PapyrusCtx *ctx)   { fn_UI_SetNumberLike(ctx, SKSE_VM_BOOL); }
static void fn_UI_SetString(PapyrusCtx *ctx) { fn_UI_SetNumberLike(ctx, SKSE_VM_STRING); }

static void ui_invoke_single(PapyrusCtx *ctx, int arg_kind) {
    const char *menu = ctx_str(ctx, 0), *target = ctx_str(ctx, 1);
    uint32_t movie = skse_get_movie_view(ctx->c, menu);
    if (!movie) return;
    if (arg_kind == SKSE_VM_NONE) {
        skse_gfx_invoke_args(ctx->c, movie, target, 0, 0);
        return;
    }
    if (arg_kind >= SKSE_VM_STRING_ARR && arg_kind <= SKSE_VM_BOOL_ARR) {
        uint32_t src_v = ctx_raw_arg(ctx, 2);
        uint32_t arr = src_v ? G32(src_v + 4u) : 0;
        uint32_t len = arr ? G32(arr + 0x08u) : 0;
        uint32_t buf = len ? gmalloc(len * 16u) : 0;
        if (buf) memset(MEM + buf, 0, (size_t)len * 16u);
        for (uint32_t i = 0; i < len && buf; i++) {
            uint32_t el = arr + 0x14u + i * 8u;
            uint32_t dst = buf + i * 16u;
            if (arg_kind == SKSE_VM_STRING_ARR) {
                uint32_t p = G32(el + 4u);
                skse_gfx_set_string(ctx->c, movie, dst, p ? GSTR(p) : "");
            } else if (arg_kind == SKSE_VM_INT_ARR) {
                skse_gfx_set_number(ctx->c, dst, (double)(int32_t)G32(el + 4u));
            } else if (arg_kind == SKSE_VM_FLOAT_ARR) {
                float f = 0.0f; uint32_t bits = G32(el + 4u); memcpy(&f, &bits, 4);
                skse_gfx_set_number(ctx->c, dst, (double)f);
            } else {
                skse_gfx_set_bool(ctx->c, dst, G32(el + 4u) != 0);
            }
        }
        skse_gfx_invoke_args(ctx->c, movie, target, buf, len);
        for (uint32_t i = 0; i < len && buf; i++) skse_gfx_release_val(ctx->c, buf + i * 16u);
        if (buf) gfree(buf);
        return;
    }

    uint32_t tmp = gmalloc(16);
    if (!tmp) return;
    memset(MEM + tmp, 0, 16);
    if (arg_kind == SKSE_VM_BOOL) skse_gfx_set_bool(ctx->c, tmp, ctx_bool(ctx, 2, 0));
    else if (arg_kind == SKSE_VM_INT) skse_gfx_set_number(ctx->c, tmp, (double)ctx_int(ctx, 2, 0));
    else if (arg_kind == SKSE_VM_FLOAT) skse_gfx_set_number(ctx->c, tmp, (double)ctx_float(ctx, 2, 0.0f));
    else if (arg_kind == SKSE_VM_STRING) skse_gfx_set_string(ctx->c, movie, tmp, ctx_str(ctx, 2));
    else if (arg_kind == SKSE_VM_IDENT) {
        uint32_t form = ctx_form(ctx, 2);
        skse_gfx_set_number(ctx->c, tmp, form ? (double)G32(form + 0x0Cu) : 0.0);
    }
    skse_gfx_invoke_args(ctx->c, movie, target, tmp, 1);
    skse_gfx_release_val(ctx->c, tmp);
    gfree(tmp);
}

static void fn_UI_InvokeBool(PapyrusCtx *ctx)    { ui_invoke_single(ctx, SKSE_VM_BOOL); }
static void fn_UI_InvokeInt(PapyrusCtx *ctx)     { ui_invoke_single(ctx, SKSE_VM_INT); }
static void fn_UI_InvokeFloat(PapyrusCtx *ctx)   { ui_invoke_single(ctx, SKSE_VM_FLOAT); }
static void fn_UI_InvokeString(PapyrusCtx *ctx)  { ui_invoke_single(ctx, SKSE_VM_STRING); }
static void fn_UI_InvokeBoolA(PapyrusCtx *ctx)   { ui_invoke_single(ctx, SKSE_VM_BOOL_ARR); }
static void fn_UI_InvokeIntA(PapyrusCtx *ctx)    { ui_invoke_single(ctx, SKSE_VM_INT_ARR); }
static void fn_UI_InvokeFloatA(PapyrusCtx *ctx)  { ui_invoke_single(ctx, SKSE_VM_FLOAT_ARR); }
static void fn_UI_InvokeStringA(PapyrusCtx *ctx) { ui_invoke_single(ctx, SKSE_VM_STRING_ARR); }
static void fn_UI_InvokeForm(PapyrusCtx *ctx)    { ui_invoke_single(ctx, SKSE_VM_IDENT); }
static void normalize_custom_menu_swf(const char *src, char *dst, size_t dst_sz) {
    if (!src) { dst[0] = '\0'; return; }
    if (strncasecmp(src, "Interface/", 10) == 0 || strncasecmp(src, "Interface\\", 10) == 0) {
        src += 10;
    }
    snprintf(dst, dst_sz, "%s", src);
    size_t len = strlen(dst);
    if (len >= 4 && (strcasecmp(dst + len - 4, ".swf") == 0 || strcasecmp(dst + len - 4, ".gfx") == 0)) {
        dst[len - 4] = '\0';
    }
}

void skse_custom_menu_create_thunk(CPU *c) {
    if (!c || !MEM) { RET(c, 0, 0); return; }
    char swf[260];
    uint32_t flags = 0;
    pthread_mutex_lock(&g_custom_menu_lock);
    snprintf(swf, sizeof(swf), "%s", g_custom_menu_swf);
    flags = g_custom_menu_flags;
    pthread_mutex_unlock(&g_custom_menu_lock);

    uint32_t gh = G32(TESV_GHEAP_PTR);
    uint32_t aa[2] = { 0x1Cu, 0u };
    uint32_t imenu = skse_valid_ptr(gh) ? skse_call_vtable(c, gh, 0x28u, 2, aa) : 0u;
    if (!skse_valid_ptr(imenu)) { RET(c, 0, 0); return; }

    skse_call_thiscall(c, TESV_IMENU_CTOR, imenu, 0, NULL);
    P32(imenu + 0x10u, flags ? flags : 0x00000808u);

    uint32_t sm = G32(TESV_SCALEFORMMGR_PTR);
    if (skse_valid_ptr(sm) && swf[0]) {
        size_t sz = strlen(swf) + 1u;
        uint32_t swf_va = gmalloc((uint32_t)sz);
        if (swf_va) {
            memcpy(MEM + swf_va, swf, sz);
            uint32_t lm_args[5] = { imenu, imenu + 0x08u, swf_va, 0u, 0u };
            skse_call_thiscall(c, TESV_SCALEFORM_LOADMOVIE, sm, 5, lm_args);
            gfree(swf_va);
        }
    }
    RET(c, imenu, 0);
}

static void queue_custom_menu_msg(CPU *c, uint32_t msg_type) {
    uint32_t q = G32(TESV_UIMESSAGEQUEUE_PTR);
    if (!skse_valid_ptr(q)) return;
    uint32_t fs = gmalloc(8u);
    if (!fs) return;
    skse_fixed_string_init(c, fs, "CustomMenu");
    uint32_t args[3] = { fs, msg_type, 0u };
    skse_call_thiscall(c, TESV_UIMESSAGE_ADD, q, 3, args);
    skse_fixed_string_release(c, fs);
    gfree(fs);
}

static void fn_UI_OpenCustomMenu(PapyrusCtx *ctx) {
    const char *swf_path = ctx_str(ctx, 0);
    uint32_t flags = (ctx->nargs > 1) ? (uint32_t)ctx_int(ctx, 1, 0) : 0u;
    if (!swf_path || !swf_path[0]) return;

    char norm[260];
    normalize_custom_menu_swf(swf_path, norm, sizeof(norm));
    if (!norm[0]) return;

    pthread_mutex_lock(&g_custom_menu_lock);
    snprintf(g_custom_menu_swf, sizeof(g_custom_menu_swf), "%s", norm);
    g_custom_menu_flags = flags;
    int need_reg = !g_custom_menu_registered;
    pthread_mutex_unlock(&g_custom_menu_lock);

    if (need_reg) {
        uint32_t mm = G32(TESV_MENUMANAGER_PTR);
        if (skse_valid_ptr(mm)) {
            uint32_t rargs[2] = { skse_guest_cstr("CustomMenu"), SKSE_THUNK_CUSTOMMENU_CREATE };
            skse_call_thiscall(ctx->c, TESV_MENUMANAGER_REGISTER, mm, 2, rargs);
            pthread_mutex_lock(&g_custom_menu_lock);
            g_custom_menu_registered = 1;
            pthread_mutex_unlock(&g_custom_menu_lock);
        }
    }
    queue_custom_menu_msg(ctx->c, 1u);
}

static void fn_UI_CloseCustomMenu(PapyrusCtx *ctx) {
    queue_custom_menu_msg(ctx->c, 3u);
}

// ---- Form / Alias / ActiveMagicEffect Scripts ----

static void fn_Form_GetName(PapyrusCtx *ctx) {
    uint32_t form = ctx_self_form(ctx);
    uint32_t fn = skse_rtti_cast(ctx->c, form, TESV_RTTI_TESForm, TESV_RTTI_TESFullName);
    if (fn) {
        uint32_t fs = G32(fn + 4u);
        if (fs > 0x10000u && fs < 0xF0000000u) {
            ctx_ret_str(ctx, GSTR(fs));
            return;
        }
    }
    ctx_ret_str(ctx, skse_form_get_name(form));
}
static void fn_Form_SetName(PapyrusCtx *ctx) {
    uint32_t form = ctx_self_form(ctx);
    const char *name = ctx_str(ctx, 0);
    if (!form) return;
    uint32_t fn = skse_rtti_cast(ctx->c, form, TESV_RTTI_TESForm, TESV_RTTI_TESFullName);
    if (fn) {
        skse_fixed_string_init(ctx->c, fn + 4u, name);
        return;
    }
    uint8_t ftype = MEM[form + 0x12u];
    switch (ftype) {
    case 0x16: case 0x17: case 0x18: case 0x19: case 0x1A: case 0x1B:
    case 0x1C: case 0x1D: case 0x1E: case 0x1F: case 0x20: case 0x21:
    case 0x23: case 0x24: case 0x26: case 0x29: case 0x2A: case 0x2B:
    case 0x2D: case 0x2E: case 0x30: case 0x31:
        skse_fixed_string_init(ctx->c, form + 0x18u, name);
        break;
    default: break;
    }
}
static void fn_Form_GetGoldValue(PapyrusCtx *ctx) {
    uint32_t form = ctx_self_form(ctx);
    if (!form) { ctx_ret_int(ctx, 0); return; }
    uint32_t a[1] = { form };
    ctx_ret_int(ctx, (int32_t)skse_call_cdecl(ctx->c, TESV_FORM_GOLD_VALUE, 1, a));
}
static void fn_Form_SetGoldValue(PapyrusCtx *ctx) {
    uint32_t form = ctx_self_form(ctx);
    int32_t val = ctx_int(ctx, 0, 0);
    uint32_t vf = skse_rtti_cast(ctx->c, form, TESV_RTTI_TESForm, TESV_RTTI_TESValueForm);
    if (vf) P32(vf + 4u, (uint32_t)val);
}
static void fn_Form_GetWeight(PapyrusCtx *ctx) {
    uint32_t form = ctx_self_form(ctx);
    uint32_t wf = skse_rtti_cast(ctx->c, form, TESV_RTTI_TESForm, TESV_RTTI_TESWeightForm);
    float w = 0.0f;
    if (wf) { uint32_t bits = G32(wf + 4u); memcpy(&w, &bits, 4); }
    ctx_ret_float(ctx, w);
}
static void fn_Form_SetWeight(PapyrusCtx *ctx) {
    uint32_t form = ctx_self_form(ctx);
    float w = ctx_float(ctx, 0, 0.0f);
    uint32_t wf = skse_rtti_cast(ctx->c, form, TESV_RTTI_TESForm, TESV_RTTI_TESWeightForm);
    if (wf) { uint32_t bits = 0; memcpy(&bits, &w, 4); P32(wf + 4u, bits); }
}
static void fn_Form_GetType(PapyrusCtx *ctx) {
    uint32_t form = ctx_self_form(ctx);
    ctx_ret_int(ctx, form ? (int32_t)MEM[form + 0x12u] : 0);
}
static void fn_Form_IsPlayable(PapyrusCtx *ctx) {
    uint32_t form = ctx_self_form(ctx);
    ctx_ret_bool(ctx, form ? ((G32(form + 0x08u) & 4u) == 0) : 0);
}
static uint32_t form_to_keyword_form(CPU *c, uint32_t form) {
    if (!form) return 0;
    uint32_t res = skse_call_cdecl(c, TESV_FORM_TO_KEYWORDFORM, 1, &form);
    return (res > 0x10000u && res < 0xF0000000u) ? res : 0u;
}
static void fn_Form_GetNumKeywords(PapyrusCtx *ctx) {
    uint32_t kwf = form_to_keyword_form(ctx->c, ctx_self_form(ctx));
    ctx_ret_int(ctx, kwf ? (int32_t)G32(kwf + 8u) : 0);
}
static void fn_Form_GetNthKeyword(PapyrusCtx *ctx) {
    int32_t idx = ctx_int(ctx, 0, -1);
    uint32_t kwf = form_to_keyword_form(ctx->c, ctx_self_form(ctx));
    uint32_t cnt = kwf ? G32(kwf + 8u) : 0u;
    uint32_t arr = kwf ? G32(kwf + 4u) : 0u;
    uint32_t kw = (kwf && skse_valid_ptr(arr) && idx >= 0 && (uint32_t)idx < cnt) ? G32(arr + (uint32_t)idx * 4u) : 0u;
    ctx_ret_form(ctx, kw);
}
static void fn_Form_GetKeywords(PapyrusCtx *ctx) {
    uint32_t ti = skse_get_form_type_info(ctx->c, ctx->reg, 0x04u);
    if (!ti) ti = skse_get_form_type_info(ctx->c, ctx->reg, 0u);
    if (!ti) return;
    uint32_t kwf = form_to_keyword_form(ctx->c, ctx_self_form(ctx));
    uint32_t cnt = kwf ? G32(kwf + 8u) : 0u;
    if (cnt > 256u) cnt = 256u;
    uint32_t src = kwf ? G32(kwf + 4u) : 0u;
    if (!skse_valid_ptr(src)) cnt = 0;
    uint32_t out = skse_vm_create_array(ctx->c, ti, cnt);
    if (!out) return;
    if (cnt > 0) {
        uint32_t tmp = gmalloc(8u);
        if (tmp) {
            for (uint32_t i = 0; i < cnt; i++) {
                uint32_t kw = G32(src + i * 4u);
                P32(tmp, 0); P32(tmp + 4u, 0);
                if (kw) skse_pack_form_typed(ctx->c, ctx->reg, tmp, kw, 0x04u);
                skse_vm_value_assign(ctx->c, out + 0x14u + i * 8u, tmp);
                skse_vm_value_destroy(ctx->c, tmp);
            }
            gfree(tmp);
        }
    }
    ctx_ret_array(ctx, ti | 1u, out);
}
static void fn_Form_HasWorldModel(PapyrusCtx *ctx) {
    ctx_ret_bool(ctx, skse_rtti_cast(ctx->c, ctx_self_form(ctx), TESV_RTTI_TESForm, TESV_RTTI_TESModel) != 0);
}
static void fn_Form_GetWorldModel(PapyrusCtx *ctx) {
    uint32_t mdl = skse_rtti_cast(ctx->c, ctx_self_form(ctx), TESV_RTTI_TESForm, TESV_RTTI_TESModel);
    uint32_t p = mdl ? G32(mdl + 4u) : 0u;
    ctx_ret_str(ctx, (p > 0x10000u && p < 0xF0000000u) ? GSTR(p) : "");
}
static void fn_Form_SetWorldModel(PapyrusCtx *ctx) {
    uint32_t mdl = skse_rtti_cast(ctx->c, ctx_self_form(ctx), TESV_RTTI_TESForm, TESV_RTTI_TESModel);
    if (mdl) skse_fixed_string_init(ctx->c, mdl + 4u, ctx_str(ctx, 0));
}

static void fn_FormList_ToArray(PapyrusCtx *ctx) {
    uint32_t flist = ctx_self_form(ctx);
    uint32_t ti = skse_get_form_type_info(ctx->c, ctx->reg, 0);
    if (!ti) return;
    uint32_t total = 0;
    if (flist && MEM) {
        uint32_t base_cnt = G32(flist + 0x1Cu);
        uint32_t added_ptr = G32(flist + 0x20u);
        uint32_t added_cnt = (added_ptr > 0x10000u && added_ptr < 0xF0000000u) ? G32(added_ptr + 0x08u) : 0u;
        if (base_cnt <= 4096u && added_cnt <= 4096u) {
            total = base_cnt + added_cnt;
        }
        if (total > 4096u) total = 4096u;
    }
    uint32_t arr = skse_vm_create_array(ctx->c, ti, total);
    if (!arr) return;
    if (total > 0) {
        uint32_t tmp = gmalloc(8);
        if (tmp) {
            for (uint32_t i = 0; i < total; i++) {
                uint32_t elem = skse_call_thiscall(ctx->c, TESV_FORMLIST_GETAT, flist, 1, &i);
                P32(tmp, 0);
                P32(tmp + 4u, 0);
                if (elem) {
                    skse_pack_form(ctx->c, ctx->reg, tmp, elem);
                }
                skse_vm_value_assign(ctx->c, arr + 0x14u + i * 8u, tmp);
                skse_vm_value_destroy(ctx->c, tmp);
            }
            gfree(tmp);
        }
    }
    ctx_ret_array(ctx, ti | 1u, arr);
}

static void fn_FormList_AddForms(PapyrusCtx *ctx) {
    uint32_t flist = ctx_self_form(ctx);
    uint32_t arr_v = ctx_raw_arg(ctx, 0);
    if (!flist || !arr_v || !MEM) return;
    uint32_t arr = G32(arr_v + 4u);
    if (arr <= 0x10000u || arr >= 0xF0000000u) return;
    uint32_t len = G32(arr + 0x08u);
    if (len > 4096u) len = 4096u;
    for (uint32_t i = 0; i < len; i++) {
        uint32_t elem = skse_unpack_form(ctx->c, arr + 0x14u + i * 8u, ctx->reg);
        if (elem) {
            skse_call_thiscall(ctx->c, TESV_FORMLIST_ADDFORM, flist, 1, &elem);
        }
    }
}

static void fn_Event_RegKey(PapyrusCtx *ctx)      { skse_events_reg_key(ctx_self_handle(ctx), (uint32_t)ctx_int(ctx, 0, 0)); }
static void fn_Event_UnregKey(PapyrusCtx *ctx)    { skse_events_unreg_key(ctx_self_handle(ctx), (uint32_t)ctx_int(ctx, 0, 0)); }
static void fn_Event_UnregAllKeys(PapyrusCtx *ctx){ skse_events_unreg_all_keys(ctx_self_handle(ctx)); }

static void fn_Event_RegCtrl(PapyrusCtx *ctx)     { skse_events_reg_control(ctx_self_handle(ctx), ctx_str(ctx, 0)); }
static void fn_Event_UnregCtrl(PapyrusCtx *ctx)   { skse_events_unreg_control(ctx_self_handle(ctx), ctx_str(ctx, 0)); }
static void fn_Event_UnregAllCtrls(PapyrusCtx *ctx){ skse_events_unreg_all_controls(ctx_self_handle(ctx)); }

static void fn_Event_RegMenu(PapyrusCtx *ctx)     { skse_events_reg_menu(ctx_self_handle(ctx), ctx_str(ctx, 0)); }
static void fn_Event_UnregMenu(PapyrusCtx *ctx)   { skse_events_unreg_menu(ctx_self_handle(ctx), ctx_str(ctx, 0)); }
static void fn_Event_UnregAllMenus(PapyrusCtx *ctx){ skse_events_unreg_all_menus(ctx_self_handle(ctx)); }

static void fn_Event_RegModEvent(PapyrusCtx *ctx)     { skse_events_reg_mod_event(ctx_self_handle(ctx), ctx_str(ctx, 0), ctx_str(ctx, 1)); }
static void fn_Event_UnregModEvent(PapyrusCtx *ctx)   { skse_events_unreg_mod_event(ctx_self_handle(ctx), ctx_str(ctx, 0)); }
static void fn_Event_UnregAllModEvents(PapyrusCtx *ctx){ skse_events_unreg_all_mod_events(ctx_self_handle(ctx)); }
static void fn_Event_SendModEvent(PapyrusCtx *ctx) {
    uint32_t sender = ctx_self_form(ctx);
    skse_events_send_mod_event(ctx->c, ctx_str(ctx, 0), ctx_str(ctx, 1), ctx_float(ctx, 2, 0.0f),
                               sender ? G32(sender + 0x0Cu) : 0u);
}
static void fn_Event_RegCameraState(PapyrusCtx *ctx)    { skse_events_reg_camera_state(ctx_self_handle(ctx)); }
static void fn_Event_UnregCameraState(PapyrusCtx *ctx)  { skse_events_unreg_camera_state(ctx_self_handle(ctx)); }
static void fn_Event_RegCrosshairRef(PapyrusCtx *ctx)   { skse_events_reg_crosshair_ref(ctx_self_handle(ctx)); }
static void fn_Event_UnregCrosshairRef(PapyrusCtx *ctx) { skse_events_unreg_crosshair_ref(ctx_self_handle(ctx)); }
static void fn_Event_RegActorAction(PapyrusCtx *ctx)    { skse_events_reg_actor_action(ctx_self_handle(ctx), (uint32_t)ctx_int(ctx, 0, 0)); }
static void fn_Event_UnregActorAction(PapyrusCtx *ctx)  { skse_events_unreg_actor_action(ctx_self_handle(ctx), (uint32_t)ctx_int(ctx, 0, 0)); }

// ---- ModEvent & UICallback Handle Scripts ----

static void fn_ModEvent_Create(PapyrusCtx *ctx)   { ctx_ret_int(ctx, skse_mod_event_create(ctx_str(ctx, 0))); }
static void fn_ModEvent_PushBool(PapyrusCtx *ctx) {
    SKSEEventArg a = { .kind = SKSE_ARG_BOOL, .i32 = ctx_bool(ctx, 1, 0) };
    skse_mod_event_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_ModEvent_PushInt(PapyrusCtx *ctx) {
    SKSEEventArg a = { .kind = SKSE_ARG_INT, .i32 = ctx_int(ctx, 1, 0) };
    skse_mod_event_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_ModEvent_PushFloat(PapyrusCtx *ctx) {
    SKSEEventArg a = { .kind = SKSE_ARG_FLOAT, .f32 = ctx_float(ctx, 1, 0.0f) };
    skse_mod_event_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_ModEvent_PushString(PapyrusCtx *ctx) {
    SKSEEventArg a; memset(&a, 0, sizeof(a));
    a.kind = SKSE_ARG_STRING;
    snprintf(a.str, sizeof(a.str), "%s", ctx_str(ctx, 1));
    skse_mod_event_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_ModEvent_PushForm(PapyrusCtx *ctx) {
    uint32_t f = ctx_form(ctx, 1);
    SKSEEventArg a = { .kind = SKSE_ARG_FORM, .form_id = f ? G32(f + 0x0Cu) : 0u };
    skse_mod_event_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_ModEvent_Send(PapyrusCtx *ctx)    { ctx_ret_bool(ctx, skse_mod_event_send(ctx->c, ctx_int(ctx, 0, 0))); }
static void fn_ModEvent_Release(PapyrusCtx *ctx) { skse_mod_event_release(ctx_int(ctx, 0, 0)); }

static void fn_UICallback_Create(PapyrusCtx *ctx) { ctx_ret_int(ctx, skse_ui_callback_create(ctx_str(ctx, 0), ctx_str(ctx, 1))); }
static void fn_UICallback_PushBool(PapyrusCtx *ctx) {
    SKSEEventArg a = { .kind = SKSE_ARG_BOOL, .i32 = ctx_bool(ctx, 1, 0) };
    skse_ui_callback_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_UICallback_PushInt(PapyrusCtx *ctx) {
    SKSEEventArg a = { .kind = SKSE_ARG_INT, .i32 = ctx_int(ctx, 1, 0) };
    skse_ui_callback_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_UICallback_PushFloat(PapyrusCtx *ctx) {
    SKSEEventArg a = { .kind = SKSE_ARG_FLOAT, .f32 = ctx_float(ctx, 1, 0.0f) };
    skse_ui_callback_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_UICallback_PushString(PapyrusCtx *ctx) {
    SKSEEventArg a; memset(&a, 0, sizeof(a));
    a.kind = SKSE_ARG_STRING;
    snprintf(a.str, sizeof(a.str), "%s", ctx_str(ctx, 1));
    skse_ui_callback_push(ctx_int(ctx, 0, 0), &a);
}
static void fn_UICallback_Send(PapyrusCtx *ctx)    { ctx_ret_bool(ctx, skse_ui_callback_send(ctx->c, ctx_int(ctx, 0, 0))); }
static void fn_UICallback_Release(PapyrusCtx *ctx) { skse_ui_callback_release(ctx_int(ctx, 0, 0)); }

// ---- NativeFunction Registration & Run Dispatch ----

static uint32_t resolve_type(CPU *c, uint32_t reg, uint32_t marker) {
    if (marker == SKSE_TYPE_FORM_MARKER) {
        return skse_get_form_type_info(c, reg, 0);
    }
    if (marker == SKSE_TYPE_FORM_ARR_MARKER) {
        uint32_t ti = skse_get_form_type_info(c, reg, 0);
        return ti ? (ti | 1u) : SKSE_VM_VAR_ARR;
    }
    if ((marker & 0xFFFF0000u) == 0xFFFE0000u) {
        uint32_t ti = skse_get_form_type_info(c, reg, marker & 0xFFu);
        return ti ? ti : skse_get_form_type_info(c, reg, 0);
    }
    if ((marker & 0xFFFF0000u) == 0xFFFD0000u) {
        uint32_t ti = skse_get_form_type_info(c, reg, marker & 0xFFu);
        if (!ti) ti = skse_get_form_type_info(c, reg, 0);
        return ti ? (ti | 1u) : SKSE_VM_VAR_ARR;
    }
    if ((marker & 0xFFFF0000u) == 0xFFFC0000u) {
        uint32_t idx = marker & 0xFFu;
        uint32_t ti = idx < SKSE_CLS_COUNT ? skse_get_form_type_info(c, reg, g_class_type_ids[idx]) : 0u;
        return ti ? ti : skse_get_form_type_info(c, reg, 0);
    }
    if ((marker & 0xFFFF0000u) == 0xFFFB0000u) {
        uint32_t idx = marker & 0xFFu;
        uint32_t ti = idx < SKSE_CLS_COUNT ? skse_get_form_type_info(c, reg, g_class_type_ids[idx]) : 0u;
        if (!ti) ti = skse_get_form_type_info(c, reg, 0);
        return ti ? (ti | 1u) : SKSE_VM_VAR_ARR;
    }
    return marker;
}

static void reg_fn(CPU *c, uint32_t reg, const char *cls, const char *name, int is_static,
                   uint32_t ret_type, int nargs, const uint32_t *arg_types, SKSEPapyrusFn fn) {
    if (g_papyrus_count >= MAX_PAPYRUS_FNS) return;
    if (!g_papyrus_vtbl_va) {
        g_papyrus_vtbl_va = gmalloc(0x64u);
        if (!g_papyrus_vtbl_va) return;
        memcpy(MEM + g_papyrus_vtbl_va, MEM + TESV_NATIVE_FN0_VTBL, 0x64u);
        P32(g_papyrus_vtbl_va + 0x54u, TESV_NATIVE_FN_HASCALLBACK);
        P32(g_papyrus_vtbl_va + 0x58u, SKSE_THUNK_PAPYRUS_RUN);
    }

    uint32_t fn_obj = skse_form_alloc(c, 0x30u);
    if (!fn_obj) return;
    memset(MEM + fn_obj, 0, 0x30u);

    uint32_t fn_name_va  = skse_guest_cstr(name);
    uint32_t cls_name_va = skse_guest_cstr(cls);
    uint32_t ctor_args[4] = { fn_name_va, cls_name_va, is_static ? 1u : 0u, (uint32_t)nargs };
    skse_call_thiscall(c, TESV_NATIVE_FN_CTOR, fn_obj, 4, ctor_args);

    P32(fn_obj + 0x00u, g_papyrus_vtbl_va);
    P32(fn_obj + 0x14u, resolve_type(c, reg, ret_type));
    uint32_t params_arr = G32(fn_obj + 0x18u);
    if (params_arr && arg_types) {
        static const char *pnames[8] = { "arg0", "arg1", "arg2", "arg3", "arg4", "arg5", "arg6", "arg7" };
        for (int i = 0; i < nargs && i < 8; i++) {
            uint32_t slot = params_arr + (uint32_t)(i * 8);
            skse_fixed_string_init(c, slot + 0u, pnames[i]);
            P32(slot + 4u, resolve_type(c, reg, arg_types[i]));
        }
    }

    uint32_t idx = g_papyrus_count++;
    g_papyrus_fns[idx].cls = cls;
    g_papyrus_fns[idx].name = name;
    g_papyrus_fns[idx].fn = fn;
    g_papyrus_fns[idx].ret_form_type = ((ret_type & 0xFFFF0000u) == 0xFFFE0000u)
                                     ? (ret_type & 0xFFu) : 0u;
    P32(fn_obj + 0x2Cu, idx + 1u);

    uint32_t rargs[1] = { fn_obj };
    skse_call_vtable(c, reg, 0x5Cu, 1, rargs);
}

static void register_event_methods_for_class(CPU *c, uint32_t reg, const char *cls) {
    uint32_t a_i[]   = { SKSE_VM_INT };
    uint32_t a_s[]   = { SKSE_VM_STRING };
    uint32_t a_ss[]  = { SKSE_VM_STRING, SKSE_VM_STRING };
    uint32_t a_ssf[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_FLOAT };

    reg_fn(c, reg, cls, "RegisterForKey",          0, SKSE_VM_NONE, 1, a_i,   fn_Event_RegKey);
    reg_fn(c, reg, cls, "UnregisterForKey",        0, SKSE_VM_NONE, 1, a_i,   fn_Event_UnregKey);
    reg_fn(c, reg, cls, "UnregisterForAllKeys",    0, SKSE_VM_NONE, 0, NULL,  fn_Event_UnregAllKeys);
    reg_fn(c, reg, cls, "RegisterForControl",      0, SKSE_VM_NONE, 1, a_s,   fn_Event_RegCtrl);
    reg_fn(c, reg, cls, "UnregisterForControl",    0, SKSE_VM_NONE, 1, a_s,   fn_Event_UnregCtrl);
    reg_fn(c, reg, cls, "UnregisterForAllControls",0, SKSE_VM_NONE, 0, NULL,  fn_Event_UnregAllCtrls);
    reg_fn(c, reg, cls, "RegisterForMenu",         0, SKSE_VM_NONE, 1, a_s,   fn_Event_RegMenu);
    reg_fn(c, reg, cls, "UnregisterForMenu",       0, SKSE_VM_NONE, 1, a_s,   fn_Event_UnregMenu);
    reg_fn(c, reg, cls, "UnregisterForAllMenus",   0, SKSE_VM_NONE, 0, NULL,  fn_Event_UnregAllMenus);
    reg_fn(c, reg, cls, "RegisterForModEvent",     0, SKSE_VM_NONE, 2, a_ss,  fn_Event_RegModEvent);
    reg_fn(c, reg, cls, "UnregisterForModEvent",   0, SKSE_VM_NONE, 1, a_s,   fn_Event_UnregModEvent);
    reg_fn(c, reg, cls, "UnregisterForAllModEvents",0,SKSE_VM_NONE, 0, NULL,  fn_Event_UnregAllModEvents);
    reg_fn(c, reg, cls, "SendModEvent",            0, SKSE_VM_NONE, 3, a_ssf, fn_Event_SendModEvent);
    reg_fn(c, reg, cls, "RegisterForCameraState",  0, SKSE_VM_NONE, 0, NULL,  fn_Event_RegCameraState);
    reg_fn(c, reg, cls, "UnregisterForCameraState",0, SKSE_VM_NONE, 0, NULL,  fn_Event_UnregCameraState);
    reg_fn(c, reg, cls, "RegisterForCrosshairRef", 0, SKSE_VM_NONE, 0, NULL,  fn_Event_RegCrosshairRef);
    reg_fn(c, reg, cls, "UnregisterForCrosshairRef",0,SKSE_VM_NONE, 0, NULL,  fn_Event_UnregCrosshairRef);
    reg_fn(c, reg, cls, "RegisterForActorAction",  0, SKSE_VM_NONE, 1, a_i,   fn_Event_RegActorAction);
    reg_fn(c, reg, cls, "UnregisterForActorAction",0, SKSE_VM_NONE, 1, a_i,   fn_Event_UnregActorAction);
}

void skse_hook_register_papyrus(CPU *c) {
    if (!c || !MEM || g_papyrus_registered) return;
    uint32_t esi = REG(c, 24); // R_ESI = VMClassRegistry**
    uint32_t reg = esi ? G32(esi) : 0;
    if (!reg) reg = skse_get_registry();
    if (!reg) return;
    g_papyrus_registered = 1;

    // Vanilla Skyrim's SkyrimVM only registers 72 built-in form types via
    // VMClassRegistry::RegisterForm (vtable +0x20). Register the 10 SKSE-added Form
    // subclasses here before resolving any SKSE_TYPE_TYPED_MARKERs.
    static const struct { uint32_t ft; const char *cls; } kSkseFormTypes[] = {
        { 0x0Cu, "HeadPart" },
        { 0x26u, "TreeObject" },
        { 0x50u, "CombatStyle" },
        { 0x5Fu, "ActorValueInfo" },
        { 0x66u, "ArmorAddon" },
        { 0x6Bu, "DefaultObjectManager" },
        { 0x78u, "EquipSlot" },
        { 0x7Du, "Art" },
        { 0x80u, "SoundDescriptor" },
        { 0x85u, "ColorForm" },
    };
    for (size_t i = 0; i < sizeof(kSkseFormTypes) / sizeof(kSkseFormTypes[0]); i++) {
        uint32_t ft_args[2] = { kSkseFormTypes[i].ft, skse_guest_cstr(kSkseFormTypes[i].cls) };
        skse_call_vtable(c, reg, 0x20u, 2, ft_args);
    }

    uint32_t a_s[]   = { SKSE_VM_STRING };
    uint32_t a_sb[]  = { SKSE_VM_STRING, SKSE_VM_BOOL };
    uint32_t a_sf[]  = { SKSE_VM_STRING, SKSE_VM_FLOAT };
    uint32_t a_si[]  = { SKSE_VM_STRING, SKSE_VM_INT };
    uint32_t a_ss[]  = { SKSE_VM_STRING, SKSE_VM_STRING };
    uint32_t a_ssi[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_INT };
    uint32_t a_sii[] = { SKSE_VM_STRING, SKSE_VM_INT, SKSE_VM_INT };
    uint32_t a_ii[]  = { SKSE_VM_INT, SKSE_VM_INT };
    uint32_t a_i[]   = { SKSE_VM_INT };
    uint32_t a_if[]  = { SKSE_VM_INT, SKSE_VM_FLOAT };
    uint32_t a_is[]  = { SKSE_VM_INT, SKSE_VM_STRING };
    uint32_t a_ib[]  = { SKSE_VM_INT, SKSE_VM_BOOL };
    uint32_t a_iForm[] = { SKSE_VM_INT, SKSE_TYPE_FORM_MARKER };
    uint32_t a_f[]   = { SKSE_VM_FLOAT };
    uint32_t a_ssb[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_BOOL };
    uint32_t a_ssf[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_FLOAT };
    uint32_t a_sss[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_STRING };
    uint32_t a_ssba[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_BOOL_ARR };
    uint32_t a_ssia[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_INT_ARR };
    uint32_t a_ssfa[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_FLOAT_ARR };
    uint32_t a_sssa[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_STRING_ARR };
    uint32_t a_ssForm[] = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_TYPE_FORM_MARKER };
    uint32_t a_fArr[] = { SKSE_VM_FLOAT_ARR, SKSE_VM_INT, SKSE_VM_FLOAT };
    uint32_t a_iArr[] = { SKSE_VM_INT_ARR, SKSE_VM_INT, SKSE_VM_INT };
    uint32_t a_bArr[] = { SKSE_VM_BOOL_ARR, SKSE_VM_INT, SKSE_VM_BOOL };
    uint32_t a_sArr[] = { SKSE_VM_STRING_ARR, SKSE_VM_INT, SKSE_VM_STRING };
    uint32_t a_formArr[] = { SKSE_TYPE_FORM_ARR_MARKER, SKSE_VM_INT, SKSE_TYPE_FORM_MARKER };
    uint32_t a_form[] = { SKSE_TYPE_FORM_MARKER };

    // SKSE
    reg_fn(c, reg, "SKSE", "GetVersion",              1, SKSE_VM_INT, 0, NULL, fn_SKSE_GetVersion);
    reg_fn(c, reg, "SKSE", "GetVersionMinor",         1, SKSE_VM_INT, 0, NULL, fn_SKSE_GetVersionMinor);
    reg_fn(c, reg, "SKSE", "GetVersionBeta",          1, SKSE_VM_INT, 0, NULL, fn_SKSE_GetVersionBeta);
    reg_fn(c, reg, "SKSE", "GetVersionRelease",       1, SKSE_VM_INT, 0, NULL, fn_SKSE_GetVersionRelease);
    reg_fn(c, reg, "SKSE", "GetPluginVersion",        1, SKSE_VM_INT, 1, a_s,  fn_SKSE_GetPluginVersion);

    // StringUtil
    reg_fn(c, reg, "StringUtil", "GetLength",     1, SKSE_VM_INT,        1, a_s,   fn_StringUtil_GetLength);
    reg_fn(c, reg, "StringUtil", "GetNthChar",    1, SKSE_VM_STRING,     2, a_si,  fn_StringUtil_GetNthChar);
    reg_fn(c, reg, "StringUtil", "IsLetter",      1, SKSE_VM_BOOL,       1, a_s,   fn_StringUtil_IsLetter);
    reg_fn(c, reg, "StringUtil", "IsDigit",       1, SKSE_VM_BOOL,       1, a_s,   fn_StringUtil_IsDigit);
    reg_fn(c, reg, "StringUtil", "IsPunctuation", 1, SKSE_VM_BOOL,       1, a_s,   fn_StringUtil_IsPunctuation);
    reg_fn(c, reg, "StringUtil", "IsPrintable",   1, SKSE_VM_BOOL,       1, a_s,   fn_StringUtil_IsPrintable);
    reg_fn(c, reg, "StringUtil", "Find",          1, SKSE_VM_INT,        3, a_ssi, fn_StringUtil_Find);
    reg_fn(c, reg, "StringUtil", "Substring",     1, SKSE_VM_STRING,     3, a_sii, fn_StringUtil_Substring);
    reg_fn(c, reg, "StringUtil", "AsOrd",         1, SKSE_VM_INT,        1, a_s,   fn_StringUtil_AsOrd);
    reg_fn(c, reg, "StringUtil", "AsChar",        1, SKSE_VM_STRING,     1, a_i,   fn_StringUtil_AsChar);
    reg_fn(c, reg, "StringUtil", "Split",         1, SKSE_VM_STRING_ARR, 2, a_ss,  fn_StringUtil_Split);

    // Math
    reg_fn(c, reg, "Math", "LeftShift",  1, SKSE_VM_INT, 2, a_ii, fn_Math_LeftShift);
    reg_fn(c, reg, "Math", "RightShift", 1, SKSE_VM_INT, 2, a_ii, fn_Math_RightShift);
    reg_fn(c, reg, "Math", "LogicalAnd", 1, SKSE_VM_INT, 2, a_ii, fn_Math_LogicalAnd);
    reg_fn(c, reg, "Math", "LogicalOr",  1, SKSE_VM_INT, 2, a_ii, fn_Math_LogicalOr);
    reg_fn(c, reg, "Math", "LogicalXor", 1, SKSE_VM_INT, 2, a_ii, fn_Math_LogicalXor);
    reg_fn(c, reg, "Math", "LogicalNot", 1, SKSE_VM_INT, 1, a_i,  fn_Math_LogicalNot);

    // Utility
    reg_fn(c, reg, "Utility", "GetINIFloat",        1, SKSE_VM_FLOAT,             1, a_s,       fn_Utility_GetINIFloat);
    reg_fn(c, reg, "Utility", "GetINIInt",          1, SKSE_VM_INT,               1, a_s,       fn_Utility_GetINIInt);
    reg_fn(c, reg, "Utility", "GetINIBool",         1, SKSE_VM_BOOL,              1, a_s,       fn_Utility_GetINIBool);
    reg_fn(c, reg, "Utility", "GetINIString",       1, SKSE_VM_STRING,            1, a_s,       fn_Utility_GetINIString);
    reg_fn(c, reg, "Utility", "CreateFloatArray",   1, SKSE_VM_FLOAT_ARR,         2, a_if,      fn_Utility_CreateFloatArray);
    reg_fn(c, reg, "Utility", "CreateIntArray",     1, SKSE_VM_INT_ARR,           2, a_ii,      fn_Utility_CreateIntArray);
    reg_fn(c, reg, "Utility", "CreateBoolArray",    1, SKSE_VM_BOOL_ARR,          2, a_ib,      fn_Utility_CreateBoolArray);
    reg_fn(c, reg, "Utility", "CreateStringArray",  1, SKSE_VM_STRING_ARR,        2, a_is,      fn_Utility_CreateStringArray);
    reg_fn(c, reg, "Utility", "CreateFormArray",    1, SKSE_TYPE_FORM_ARR_MARKER, 2, a_iForm,   fn_Utility_CreateFormArray);
    reg_fn(c, reg, "Utility", "ResizeFloatArray",   1, SKSE_VM_FLOAT_ARR,         3, a_fArr,    fn_Utility_ResizeFloatArray);
    reg_fn(c, reg, "Utility", "ResizeIntArray",     1, SKSE_VM_INT_ARR,           3, a_iArr,    fn_Utility_ResizeIntArray);
    reg_fn(c, reg, "Utility", "ResizeBoolArray",    1, SKSE_VM_BOOL_ARR,          3, a_bArr,    fn_Utility_ResizeBoolArray);
    reg_fn(c, reg, "Utility", "ResizeStringArray",  1, SKSE_VM_STRING_ARR,        3, a_sArr,    fn_Utility_ResizeStringArray);
    reg_fn(c, reg, "Utility", "ResizeFormArray",    1, SKSE_TYPE_FORM_ARR_MARKER, 3, a_formArr, fn_Utility_ResizeFormArray);

    // Game
    reg_fn(c, reg, "Game", "GetModCount",                1, SKSE_VM_INT,           0, NULL,   fn_Game_GetModCount);
    reg_fn(c, reg, "Game", "GetModName",                 1, SKSE_VM_STRING,        1, a_i,    fn_Game_GetModName);
    reg_fn(c, reg, "Game", "GetModByName",               1, SKSE_VM_INT,           1, a_s,    fn_Game_GetModByName);
    reg_fn(c, reg, "Game", "GetModAuthor",               1, SKSE_VM_STRING,        1, a_i,    fn_Game_GetModAuthor);
    reg_fn(c, reg, "Game", "GetModDescription",          1, SKSE_VM_STRING,        1, a_i,    fn_Game_GetModDescription);
    reg_fn(c, reg, "Game", "GetModDependencyCount",      1, SKSE_VM_INT,           1, a_i,    fn_Game_GetModDepCount);
    reg_fn(c, reg, "Game", "GetNthModDependency",        1, SKSE_VM_INT,           2, a_ii,   fn_Game_GetNthModDep);
    reg_fn(c, reg, "Game", "GetFormEx",                  1, SKSE_TYPE_FORM_MARKER, 1, a_i,    fn_Game_GetFormEx);
    reg_fn(c, reg, "Game", "GetGameSettingFloat",        1, SKSE_VM_FLOAT,         1, a_s,    fn_Game_GetGameSettingFloat);
    reg_fn(c, reg, "Game", "GetGameSettingInt",          1, SKSE_VM_INT,           1, a_s,    fn_Game_GetGameSettingInt);
    reg_fn(c, reg, "Game", "GetGameSettingString",       1, SKSE_VM_STRING,        1, a_s,    fn_Game_GetGameSettingString);
    reg_fn(c, reg, "Game", "SetGameSettingFloat",        1, SKSE_VM_NONE,          2, a_sf,   fn_Game_SetGameSettingFloat);
    reg_fn(c, reg, "Game", "SetGameSettingInt",          1, SKSE_VM_NONE,          2, a_si,   fn_Game_SetGameSettingInt);
    reg_fn(c, reg, "Game", "SetGameSettingBool",         1, SKSE_VM_NONE,          2, a_sb,   fn_Game_SetGameSettingBool);
    reg_fn(c, reg, "Game", "SetGameSettingString",       1, SKSE_VM_NONE,          2, a_ss,   fn_Game_SetGameSettingString);
    reg_fn(c, reg, "Game", "GetCameraState",             1, SKSE_VM_INT,           0, NULL,   fn_Game_GetCameraState);
    reg_fn(c, reg, "Game", "GetPlayerMovementMode",      1, SKSE_VM_BOOL,          0, NULL,   fn_Game_GetPlayerMoveCtrl);
    reg_fn(c, reg, "Game", "GetPerkPoints",              1, SKSE_VM_INT,           0, NULL,   fn_Game_GetPerkPoints);
    reg_fn(c, reg, "Game", "SetPerkPoints",              1, SKSE_VM_NONE,          1, a_i,    fn_Game_SetPerkPoints);
    reg_fn(c, reg, "Game", "ModPerkPoints",              1, SKSE_VM_NONE,          1, a_i,    fn_Game_ModPerkPoints);
    reg_fn(c, reg, "Game", "GetPlayerExperience",        1, SKSE_VM_FLOAT,         0, NULL,   fn_Game_GetPlayerXP);
    reg_fn(c, reg, "Game", "SetPlayerExperience",        1, SKSE_VM_NONE,          1, a_f,    fn_Game_SetPlayerXP);
    reg_fn(c, reg, "Game", "GetExperienceForLevel",      1, SKSE_VM_FLOAT,         1, a_i,    fn_Game_GetXPForLevel);
    reg_fn(c, reg, "Game", "IsObjectFavorited",          1, SKSE_VM_BOOL,          1, a_form, fn_Game_IsFavorited);

    // Input
    reg_fn(c, reg, "Input", "IsKeyPressed",      1, SKSE_VM_BOOL,   1, a_i,  fn_Input_IsKeyPressed);
    reg_fn(c, reg, "Input", "TapKey",            1, SKSE_VM_NONE,   1, a_i,  fn_Input_TapKey);
    reg_fn(c, reg, "Input", "HoldKey",           1, SKSE_VM_NONE,   1, a_i,  fn_Input_HoldKey);
    reg_fn(c, reg, "Input", "ReleaseKey",        1, SKSE_VM_NONE,   1, a_i,  fn_Input_ReleaseKey);
    reg_fn(c, reg, "Input", "GetNumKeysPressed", 1, SKSE_VM_INT,    0, NULL, fn_Input_GetNumKeysPressed);
    reg_fn(c, reg, "Input", "GetNthKeyPressed",  1, SKSE_VM_INT,    1, a_i,  fn_Input_GetNthKeyPressed);
    reg_fn(c, reg, "Input", "GetMappedKey",      1, SKSE_VM_INT,    2, a_si, fn_Input_GetMappedKey);
    reg_fn(c, reg, "Input", "GetMappedControl",  1, SKSE_VM_STRING, 1, a_i,  fn_Input_GetMappedCtrl);

    // UI
    reg_fn(c, reg, "UI", "IsMenuOpen",         1, SKSE_VM_BOOL,   1, a_s,      fn_UI_IsMenuOpen);
    reg_fn(c, reg, "UI", "IsTextInputEnabled", 1, SKSE_VM_BOOL,   0, NULL,     fn_UI_IsTextInputEnabled);
    reg_fn(c, reg, "UI", "GetInt",             1, SKSE_VM_INT,    2, a_ss,     fn_UI_GetInt);
    reg_fn(c, reg, "UI", "GetFloat",           1, SKSE_VM_FLOAT,  2, a_ss,     fn_UI_GetFloat);
    reg_fn(c, reg, "UI", "GetBool",            1, SKSE_VM_BOOL,   2, a_ss,     fn_UI_GetBool);
    reg_fn(c, reg, "UI", "GetString",          1, SKSE_VM_STRING, 2, a_ss,     fn_UI_GetString);
    reg_fn(c, reg, "UI", "SetInt",             1, SKSE_VM_NONE,   3, a_ssi,    fn_UI_SetInt);
    reg_fn(c, reg, "UI", "SetFloat",           1, SKSE_VM_NONE,   3, a_ssf,    fn_UI_SetFloat);
    reg_fn(c, reg, "UI", "SetBool",            1, SKSE_VM_NONE,   3, a_ssb,    fn_UI_SetBool);
    reg_fn(c, reg, "UI", "SetString",          1, SKSE_VM_NONE,   3, a_sss,    fn_UI_SetString);
    reg_fn(c, reg, "UI", "InvokeBool",         1, SKSE_VM_NONE,   3, a_ssb,    fn_UI_InvokeBool);
    reg_fn(c, reg, "UI", "InvokeInt",          1, SKSE_VM_NONE,   3, a_ssi,    fn_UI_InvokeInt);
    reg_fn(c, reg, "UI", "InvokeFloat",        1, SKSE_VM_NONE,   3, a_ssf,    fn_UI_InvokeFloat);
    reg_fn(c, reg, "UI", "InvokeString",       1, SKSE_VM_NONE,   3, a_sss,    fn_UI_InvokeString);
    reg_fn(c, reg, "UI", "InvokeBoolA",        1, SKSE_VM_NONE,   3, a_ssba,   fn_UI_InvokeBoolA);
    reg_fn(c, reg, "UI", "InvokeIntA",         1, SKSE_VM_NONE,   3, a_ssia,   fn_UI_InvokeIntA);
    reg_fn(c, reg, "UI", "InvokeFloatA",       1, SKSE_VM_NONE,   3, a_ssfa,   fn_UI_InvokeFloatA);
    reg_fn(c, reg, "UI", "InvokeStringA",      1, SKSE_VM_NONE,   3, a_sssa,   fn_UI_InvokeStringA);
    reg_fn(c, reg, "UI", "InvokeForm",         1, SKSE_VM_NONE,   3, a_ssForm, fn_UI_InvokeForm);
    reg_fn(c, reg, "UI", "OpenCustomMenu",     1, SKSE_VM_NONE,   2, a_si,     fn_UI_OpenCustomMenu);
    reg_fn(c, reg, "UI", "CloseCustomMenu",    1, SKSE_VM_NONE,   0, NULL,     fn_UI_CloseCustomMenu);

    // Form getters & setters + Event hooks on Form / Alias / ActiveMagicEffect
    reg_fn(c, reg, "Form", "GetName",           0, SKSE_VM_STRING, 0, NULL,   fn_Form_GetName);
    reg_fn(c, reg, "Form", "SetName",           0, SKSE_VM_NONE,   1, a_s,    fn_Form_SetName);
    reg_fn(c, reg, "Form", "GetGoldValue",      0, SKSE_VM_INT,    0, NULL,   fn_Form_GetGoldValue);
    reg_fn(c, reg, "Form", "SetGoldValue",      0, SKSE_VM_NONE,   1, a_i,    fn_Form_SetGoldValue);
    reg_fn(c, reg, "Form", "GetWeight",         0, SKSE_VM_FLOAT,  0, NULL,   fn_Form_GetWeight);
    reg_fn(c, reg, "Form", "SetWeight",         0, SKSE_VM_NONE,   1, a_f,    fn_Form_SetWeight);
    reg_fn(c, reg, "Form", "GetType",           0, SKSE_VM_INT,    0, NULL,   fn_Form_GetType);
    reg_fn(c, reg, "Form", "IsPlayable",        0, SKSE_VM_BOOL,   0, NULL,   fn_Form_IsPlayable);
    reg_fn(c, reg, "Form", "GetNumKeywords",    0, SKSE_VM_INT,                    0, NULL,   fn_Form_GetNumKeywords);
    reg_fn(c, reg, "Form", "GetNthKeyword",     0, SKSE_TYPE_TYPED_MARKER(0x04),   1, a_i,    fn_Form_GetNthKeyword);
    reg_fn(c, reg, "Form", "GetKeywords",       0, SKSE_TYPE_TYPED_ARR_MARKER(0x04),0,NULL,   fn_Form_GetKeywords);
    reg_fn(c, reg, "Form", "HasWorldModel",     0, SKSE_VM_BOOL,   0, NULL,   fn_Form_HasWorldModel);
    reg_fn(c, reg, "Form", "GetWorldModelPath", 0, SKSE_VM_STRING, 0, NULL,   fn_Form_GetWorldModel);
    reg_fn(c, reg, "Form", "SetWorldModelPath", 0, SKSE_VM_NONE,   1, a_s,    fn_Form_SetWorldModel);

    reg_fn(c, reg, "FormList", "ToArray",  0, SKSE_TYPE_FORM_ARR_MARKER, 0, NULL,      fn_FormList_ToArray);
    reg_fn(c, reg, "FormList", "AddForms", 0, SKSE_VM_NONE,              1, a_formArr, fn_FormList_AddForms);

    register_event_methods_for_class(c, reg, "Form");
    register_event_methods_for_class(c, reg, "Alias");
    register_event_methods_for_class(c, reg, "ActiveMagicEffect");

    // ModEvent
    reg_fn(c, reg, "ModEvent", "Create",     1, SKSE_VM_INT,  1, a_s,     fn_ModEvent_Create);
    reg_fn(c, reg, "ModEvent", "PushBool",   1, SKSE_VM_NONE, 2, a_ib,    fn_ModEvent_PushBool);
    reg_fn(c, reg, "ModEvent", "PushInt",    1, SKSE_VM_NONE, 2, a_ii,    fn_ModEvent_PushInt);
    reg_fn(c, reg, "ModEvent", "PushFloat",  1, SKSE_VM_NONE, 2, a_if,    fn_ModEvent_PushFloat);
    reg_fn(c, reg, "ModEvent", "PushString", 1, SKSE_VM_NONE, 2, a_is,    fn_ModEvent_PushString);
    reg_fn(c, reg, "ModEvent", "PushForm",   1, SKSE_VM_NONE, 2, a_iForm, fn_ModEvent_PushForm);
    reg_fn(c, reg, "ModEvent", "Send",       1, SKSE_VM_BOOL, 1, a_i,     fn_ModEvent_Send);
    reg_fn(c, reg, "ModEvent", "Release",    1, SKSE_VM_NONE, 1, a_i,     fn_ModEvent_Release);

    // UICallback
    reg_fn(c, reg, "UICallback", "Create",     1, SKSE_VM_INT,  2, a_ss, fn_UICallback_Create);
    reg_fn(c, reg, "UICallback", "PushBool",   1, SKSE_VM_NONE, 2, a_ib, fn_UICallback_PushBool);
    reg_fn(c, reg, "UICallback", "PushInt",    1, SKSE_VM_NONE, 2, a_ii, fn_UICallback_PushInt);
    reg_fn(c, reg, "UICallback", "PushFloat",  1, SKSE_VM_NONE, 2, a_if, fn_UICallback_PushFloat);
    reg_fn(c, reg, "UICallback", "PushString", 1, SKSE_VM_NONE, 2, a_is, fn_UICallback_PushString);
    reg_fn(c, reg, "UICallback", "Send",       1, SKSE_VM_BOOL, 1, a_i,  fn_UICallback_Send);
    reg_fn(c, reg, "UICallback", "Release",    1, SKSE_VM_NONE, 1, a_i,  fn_UICallback_Release);

    skse_register_phase3_papyrus(c, reg);
    skse_register_phase4a_papyrus(c, reg);
    skse_register_phase4b_papyrus(c, reg);
    skse_register_phase4c_papyrus(c, reg);
    skse_register_native_plugins(c, reg);
    skse_refresh_mod_name_cache();

    fprintf(stderr, "[skse] registered %u native Papyrus functions (v%d.%d.%d.%d)\n",
            g_papyrus_count, SKSE_VERSION_MAJOR, SKSE_VERSION_MINOR,
            SKSE_VERSION_BETA, SKSE_VERSION_RELEASE_IDX);
}

int         skse_valid_ptr(uint32_t p)                                { return MEM != NULL && p > 0x10000u && p < 0xF0000000u; }
uint32_t    skse_ctx_raw_arg(PapyrusCtx *ctx, int idx)                { return ctx_raw_arg(ctx, idx); }
int32_t     skse_ctx_int(PapyrusCtx *ctx, int idx, int32_t def)       { return ctx_int(ctx, idx, def); }
float       skse_ctx_float(PapyrusCtx *ctx, int idx, float def)       { return ctx_float(ctx, idx, def); }
int         skse_ctx_bool(PapyrusCtx *ctx, int idx, int def)          { return ctx_bool(ctx, idx, def); }
const char *skse_ctx_str(PapyrusCtx *ctx, int idx)                    { return ctx_str(ctx, idx); }
uint32_t    skse_ctx_form(PapyrusCtx *ctx, int idx)                   { return ctx_form(ctx, idx); }
uint32_t    skse_ctx_self_form(PapyrusCtx *ctx)                       { return ctx_self_form(ctx); }
uint64_t    skse_ctx_self_handle(PapyrusCtx *ctx)                     { return ctx_self_handle(ctx); }
void skse_ctx_ret_bool(PapyrusCtx *ctx, int b)                        { ctx_ret_bool(ctx, b); }
void skse_ctx_ret_int(PapyrusCtx *ctx, int32_t val)                   { ctx_ret_int(ctx, val); }
void skse_ctx_ret_float(PapyrusCtx *ctx, float val)                   { ctx_ret_float(ctx, val); }
void skse_ctx_ret_str(PapyrusCtx *ctx, const char *s)                 { ctx_ret_str(ctx, s); }
void skse_ctx_ret_form(PapyrusCtx *ctx, uint32_t form_ptr)            { ctx_ret_form(ctx, form_ptr); }
void skse_ctx_ret_array(PapyrusCtx *ctx, uint32_t t, uint32_t arr)    { ctx_ret_array(ctx, t, arr); }
void skse_reg_papyrus_fn(CPU *c, uint32_t reg, const char *cls, const char *name,
                         int is_static, uint32_t ret_type, int nargs,
                         const uint32_t *arg_types, SKSEPapyrusFn fn) {
    reg_fn(c, reg, cls, name, is_static, ret_type, nargs, arg_types, fn);
}

static int g_papyrus_err_logged;
void skse_hook_papyrus_error(CPU *c) {
    if (!c || !MEM || g_papyrus_err_logged >= 120) return;
    uint32_t msg_va = ARG(c, 0);
    if (msg_va <= 0x10000u || msg_va >= 0xF0000000u) return;
    const char *msg = GSTR(msg_va);
    if (!msg || !msg[0]) return;
    if (strstr(msg, "Unbound native") || strstr(msg, "Native ") || strstr(msg, "does not match")) {
        g_papyrus_err_logged++;
        fprintf(stderr, "[skse-papyrus] %s\n", msg);
    }
}

void skse_papyrus_run_thunk(CPU *c) {
    uint32_t fn_obj  = REG(c, R_ECX);
    uint32_t base_v  = ARG(c, 0);
    uint32_t reg     = ARG(c, 1);
    uint32_t res_val = ARG(c, 3);
    uint32_t frame   = ARG(c, 4);

    if (!fn_obj || !MEM) {
        RET(c, 0, 5);
        return;
    }

    uint32_t id_plus_1 = G32(fn_obj + 0x2Cu);
    if (id_plus_1 == 0 || id_plus_1 - 1u >= g_papyrus_count) {
        RET(c, 0, 5);
        return;
    }

    PapyrusCtx ctx;
    ctx.c = c;
    ctx.reg = reg ? reg : skse_get_registry();
    ctx.base_val = base_v;
    ctx.frame = frame;
    ctx.res_val = res_val;
    ctx.nargs = (int)(G32(fn_obj + 0x1Cu) & 0xFFFFu);
    ctx.ret_form_type = g_papyrus_fns[id_plus_1 - 1u].ret_form_type;
    ctx.page_off = 0;
    if (frame) {
        uint32_t a[1] = { frame };
        ctx.page_off = skse_call_thiscall(c, TESV_FRAME_PAGE_OFFSET, G32(frame), 1, a);
    }

    SKSEPapyrusFn handler = g_papyrus_fns[id_plus_1 - 1u].fn;
    if (handler) handler(&ctx);

    RET(c, 1, 5);
}
