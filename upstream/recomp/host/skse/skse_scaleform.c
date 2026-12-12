#include "skse_scaleform.h"
#include "skse_guest.h"
#include "skse_events.h"
#include "mod_vfs.h"
#include <ctype.h>
#include <dirent.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

typedef struct {
    char key[96];
    int count;
    double values[32];
} StoredIndexEntry;

#define MAX_STORED_INDICES 64
#define MAX_GFX_FUNCTIONS  32

typedef void (*SKSEGFxFn)(CPU *c, uint32_t params_ptr);

typedef struct {
    const char *name;
    SKSEGFxFn fn;
} SKSEGFxEntry;

static pthread_mutex_t  g_gfx_lock = PTHREAD_MUTEX_INITIALIZER;
static StoredIndexEntry g_stored_indices[MAX_STORED_INDICES];
static int              g_stored_count;
static int              g_log_movies_count;
static uint32_t         g_gfx_vtbl_va;
static uint32_t         g_gfx_handler_objs[MAX_GFX_FUNCTIONS];
static SKSEGFxEntry     g_gfx_funcs[MAX_GFX_FUNCTIONS];
static int              g_gfx_func_count;
static uint32_t         g_scaleform_translator;
static int              g_bsa_trans_loaded;

void skse_scaleform_reset(void) {
    pthread_mutex_lock(&g_gfx_lock);
    memset(g_stored_indices, 0, sizeof(g_stored_indices));
    g_stored_count = 0;
    g_log_movies_count = 0;
    g_gfx_vtbl_va = 0;
    memset(g_gfx_handler_objs, 0, sizeof(g_gfx_handler_objs));
    g_scaleform_translator = 0;
    g_bsa_trans_loaded = 0;
    pthread_mutex_unlock(&g_gfx_lock);
}

void skse_store_indices(const char *key, const double *vals, int count) {
    if (!key || !key[0]) return;
    if (count < 0) count = 0;
    if (count > 32) count = 32;
    pthread_mutex_lock(&g_gfx_lock);
    int idx = -1;
    for (int i = 0; i < g_stored_count; i++) {
        if (strcasecmp(g_stored_indices[i].key, key) == 0) { idx = i; break; }
    }
    if (idx < 0 && g_stored_count < MAX_STORED_INDICES) {
        idx = g_stored_count++;
    }
    if (idx >= 0) {
        snprintf(g_stored_indices[idx].key, sizeof(g_stored_indices[idx].key), "%s", key);
        g_stored_indices[idx].count = count;
        for (int i = 0; i < count; i++) g_stored_indices[idx].values[i] = vals[i];
    }
    pthread_mutex_unlock(&g_gfx_lock);
}

int skse_load_indices(const char *key, double *out_vals, int max_count) {
    if (!key || !key[0]) return 0;
    pthread_mutex_lock(&g_gfx_lock);
    for (int i = 0; i < g_stored_count; i++) {
        if (strcasecmp(g_stored_indices[i].key, key) == 0) {
            int n = g_stored_indices[i].count;
            if (n > max_count) n = max_count;
            for (int k = 0; k < n; k++) out_vals[k] = g_stored_indices[i].values[k];
            pthread_mutex_unlock(&g_gfx_lock);
            return n;
        }
    }
    pthread_mutex_unlock(&g_gfx_lock);
    return 0;
}

// ---- GFxValue manipulation ----

void skse_gfx_release_val(CPU *c, uint32_t gfx_val) {
    if (!gfx_val || !MEM) return;
    uint32_t tp = G32(gfx_val + 4u);
    if (tp & SKSE_GFX_MANAGED) {
        uint32_t iface = G32(gfx_val + 0u);
        uint32_t data = G32(gfx_val + 8u);
        if (iface) {
            uint32_t args[2] = { gfx_val, data };
            skse_call_thiscall(c, TESV_GFX_OBJECT_RELEASE, iface, 2, args);
        }
        P32(gfx_val + 0u, 0);
    }
    P32(gfx_val + 4u, SKSE_GFX_UNDEFINED);
    P32(gfx_val + 8u, 0);
    P32(gfx_val + 12u, 0);
}

void skse_gfx_set_bool(CPU *c, uint32_t gfx_val, int b) {
    if (!gfx_val || !MEM) return;
    skse_gfx_release_val(c, gfx_val);
    P32(gfx_val + 4u, SKSE_GFX_BOOL);
    MEM[gfx_val + 8u] = b ? 1 : 0;
}

void skse_gfx_set_number(CPU *c, uint32_t gfx_val, double num) {
    if (!gfx_val || !MEM) return;
    skse_gfx_release_val(c, gfx_val);
    P32(gfx_val + 4u, SKSE_GFX_NUMBER);
    memcpy(MEM + gfx_val + 8u, &num, 8);
}

void skse_gfx_set_string(CPU *c, uint32_t movie, uint32_t gfx_val, const char *s) {
    if (!gfx_val || !MEM) return;
    skse_gfx_release_val(c, gfx_val);
    if (movie) {
        uint32_t s_va = skse_guest_cstr(s ? s : "");
        uint32_t args[2] = { gfx_val, s_va };
        skse_call_vtable(c, movie, 0x2c, 2, args);
    } else {
        P32(gfx_val + 4u, SKSE_GFX_STRING);
        P32(gfx_val + 8u, skse_guest_cstr(s ? s : ""));
    }
}

static uint32_t gfx_val_type(uint32_t gfx_val) {
    return G32(gfx_val + 4u) & 0x8fu;
}

double skse_gfx_val_number(uint32_t gfx_val) {
    uint32_t tp = gfx_val_type(gfx_val);
    if (tp == SKSE_GFX_NUMBER) {
        double d = 0.0;
        memcpy(&d, MEM + gfx_val + 8u, 8);
        return d;
    }
    if (tp == SKSE_GFX_BOOL) return MEM[gfx_val + 8u] ? 1.0 : 0.0;
    return 0.0;
}

int skse_gfx_val_bool(uint32_t gfx_val) {
    uint32_t tp = gfx_val_type(gfx_val);
    if (tp == SKSE_GFX_BOOL) return MEM[gfx_val + 8u] != 0;
    if (tp == SKSE_GFX_NUMBER) return skse_gfx_val_number(gfx_val) != 0.0;
    return 0;
}

const char *skse_gfx_val_string(uint32_t gfx_val) {
    uint32_t tp = gfx_val_type(gfx_val);
    if (tp != SKSE_GFX_STRING) return "";
    uint32_t p = G32(gfx_val + 8u);
    if (!p) return "";
    if (G32(gfx_val + 4u) & SKSE_GFX_MANAGED) {
        uint32_t cstr = G32(p);
        return cstr ? GSTR(cstr) : "";
    }
    return GSTR(p);
}

static double gfx_val_number(uint32_t gfx_val) { return skse_gfx_val_number(gfx_val); }
static const char *gfx_val_string(uint32_t gfx_val) { return skse_gfx_val_string(gfx_val); }

int skse_gfx_get_var(CPU *c, uint32_t movie, const char *path, uint32_t out_gfx_val) {
    if (!c || !movie || !path || !out_gfx_val || !MEM) return 0;
    memset(MEM + out_gfx_val, 0, 16);
    uint32_t args[2] = { out_gfx_val, skse_guest_cstr(path) };
    return (skse_call_vtable(c, movie, 0x44, 2, args) & 0xffu) != 0;
}

int skse_gfx_set_var(CPU *c, uint32_t movie, const char *path, uint32_t gfx_val) {
    if (!c || !movie || !path || !gfx_val || !MEM) return 0;
    uint32_t args[3] = { skse_guest_cstr(path), gfx_val, 0u };
    return (skse_call_vtable(c, movie, 0x40, 3, args) & 0xffu) != 0;
}

int skse_gfx_invoke_args(CPU *c, uint32_t movie, const char *path, uint32_t args_arr, uint32_t nargs) {
    if (!c || !movie || !path || !MEM) return 0;
    uint32_t args[3] = { skse_guest_cstr(path), args_arr, nargs };
    return (skse_call_thiscall(c, TESV_GFX_MOVIE_INVOKE, movie, 3, args) & 0xffu) != 0;
}

int skse_gfx_set_member(CPU *c, uint32_t obj_val, const char *name, uint32_t member_val) {
    if (!obj_val || !name || !member_val || !MEM) return 0;
    uint32_t iface = G32(obj_val + 0u);
    uint32_t data = G32(obj_val + 8u);
    if (!iface || !data) return 0;
    uint32_t is_disp = (gfx_val_type(obj_val) == SKSE_GFX_DISPLAY) ? 1u : 0u;
    uint32_t args[4] = { data, skse_guest_cstr(name), member_val, is_disp };
    return (skse_call_thiscall(c, TESV_GFX_SET_MEMBER, iface, 4, args) & 0xffu) != 0;
}

int skse_gfx_get_member(CPU *c, uint32_t obj_val, const char *name, uint32_t out_val) {
    if (!obj_val || !name || !out_val || !MEM) return 0;
    memset(MEM + out_val, 0, 16);
    uint32_t iface = G32(obj_val + 0u);
    uint32_t data = G32(obj_val + 8u);
    if (!iface || !data) return 0;
    uint32_t is_disp = (gfx_val_type(obj_val) == SKSE_GFX_DISPLAY) ? 1u : 0u;
    uint32_t args[4] = { data, skse_guest_cstr(name), out_val, is_disp };
    return (skse_call_thiscall(c, TESV_GFX_GET_MEMBER, iface, 4, args) & 0xffu) != 0;
}

int skse_gfx_push_back(CPU *c, uint32_t arr_val, uint32_t elem_val) {
    if (!arr_val || !elem_val || !MEM) return 0;
    uint32_t iface = G32(arr_val + 0u);
    uint32_t data = G32(arr_val + 8u);
    if (!iface || !data) return 0;
    uint32_t args[2] = { data, elem_val };
    return (skse_call_thiscall(c, TESV_GFX_PUSH_BACK, iface, 2, args) & 0xffu) != 0;
}

uint32_t skse_gfx_get_array_size(CPU *c, uint32_t arr_val) {
    if (!arr_val || !MEM) return 0;
    uint32_t iface = G32(arr_val + 0u);
    uint32_t data = G32(arr_val + 8u);
    if (!iface || !data) return 0;
    uint32_t args[1] = { data };
    return skse_call_thiscall(c, TESV_GFX_GET_ARRAY_SIZE, iface, 1, args);
}

int skse_gfx_get_element(CPU *c, uint32_t arr_val, uint32_t idx, uint32_t out_val) {
    if (!arr_val || !out_val || !MEM) return 0;
    memset(MEM + out_val, 0, 16);
    uint32_t iface = G32(arr_val + 0u);
    uint32_t data = G32(arr_val + 8u);
    if (!iface || !data) return 0;
    uint32_t args[3] = { data, idx, out_val };
    return (skse_call_thiscall(c, TESV_GFX_GET_ELEMENT, iface, 3, args) & 0xffu) != 0;
}

static void create_object(CPU *c, uint32_t movie, uint32_t out_val) {
    memset(MEM + out_val, 0, 16);
    uint32_t args[4] = { out_val, 0u, 0u, 0u };
    skse_call_vtable(c, movie, 0x34, 4, args);
}

static void create_array(CPU *c, uint32_t movie, uint32_t out_val) {
    memset(MEM + out_val, 0, 16);
    uint32_t args[1] = { out_val };
    skse_call_vtable(c, movie, 0x38, 1, args);
}

static void set_member_number(CPU *c, uint32_t obj, uint32_t tmp, const char *k, double v) {
    skse_gfx_set_number(c, tmp, v);
    skse_gfx_set_member(c, obj, k, tmp);
    skse_gfx_release_val(c, tmp);
}

static void set_member_string(CPU *c, uint32_t movie, uint32_t obj, uint32_t tmp, const char *k, const char *s) {
    skse_gfx_set_string(c, movie, tmp, s);
    skse_gfx_set_member(c, obj, k, tmp);
    skse_gfx_release_val(c, tmp);
}

// ---- _global.skse Callbacks ----

static void gfx_fn_Log(CPU *c, uint32_t params) {
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    if (argc >= 1 && args) {
        fprintf(stderr, "[skse-ui] %s\n", gfx_val_string(args));
    }
    (void)c;
}

static void gfx_fn_AllowTextInput(CPU *c, uint32_t params) {
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    if (argc < 1 || !args) return;
    int allow = (gfx_val_type(args) == SKSE_GFX_BOOL) ? (MEM[args + 8u] != 0) : (gfx_val_number(args) != 0.0);
    uint32_t im = G32(TESV_INPUTMANAGER_PTR);
    if (im) {
        uint32_t a[1] = { allow ? 1u : 0u };
        skse_call_thiscall(c, TESV_ALLOW_TEXT_INPUT, im, 1, a);
    }
}

static void gfx_fn_SendModEvent(CPU *c, uint32_t params) {
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    if (argc < 1 || !args) return;
    char ev[64] = "";
    char str_arg[256] = "";
    float num_arg = 0.0f;
    uint32_t form_id = 0;

    snprintf(ev, sizeof(ev), "%s", gfx_val_string(args + 0u));
    if (argc >= 2 && gfx_val_type(args + 16u) == SKSE_GFX_STRING) {
        snprintf(str_arg, sizeof(str_arg), "%s", gfx_val_string(args + 16u));
    }
    if (argc >= 3) {
        num_arg = (float)gfx_val_number(args + 32u);
    }
    if (argc >= 4) {
        form_id = (uint32_t)gfx_val_number(args + 48u);
    }
    skse_events_send_mod_event(c, ev, str_arg, num_arg, form_id);
}

static void gfx_fn_OpenOrCloseMenu(CPU *c, uint32_t params, uint32_t msg_type) {
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    if (argc < 1 || !args) return;
    const char *name = gfx_val_string(args);
    uint32_t uimq = G32(TESV_UIMESSAGEQUEUE_PTR);
    if (!uimq || !name || !name[0]) return;
    uint32_t scratch = gmalloc(8);
    if (!scratch) return;
    skse_fixed_string_init(c, scratch, name);
    uint32_t a[3] = { scratch, msg_type, 0u };
    skse_call_thiscall(c, TESV_UIMESSAGE_ADD, uimq, 3, a);
    skse_fixed_string_release(c, scratch);
    gfree(scratch);
}

static void gfx_fn_CloseMenu(CPU *c, uint32_t params) {
    gfx_fn_OpenOrCloseMenu(c, params, 3u);
}

static void gfx_fn_OpenMenu(CPU *c, uint32_t params) {
    gfx_fn_OpenOrCloseMenu(c, params, 1u);
}

static void gfx_fn_GetMappedKey(CPU *c, uint32_t params) {
    uint32_t ret = G32(params + 0x00u);
    if (!ret) return;
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    const char *ctrl = (argc >= 1 && args) ? gfx_val_string(args) : "";
    int dev_type = (argc >= 2 && args) ? (int)gfx_val_number(args + 16u) : 0;

    static const struct {
        const char *name;
        int gamepad;
        int keyboard;
    } kmap[] = {
        { "Accept",             276, 28  },
        { "Cancel",             277, 15  },
        { "XButton",            278, 19  },
        { "YButton",            279, 57  },
        { "PageUp",             274, 201 },
        { "PageDown",           275, 209 },
        { "Ready Weapon",       278, 19  },
        { "Jump",               279, 57  },
        { "Activate",           276, 18  },
        { "Sneak",              272, 29  },
        { "Sprint",             274, 56  },
        { "Left Attack/Block",  274, 201 },
        { "Right Attack/Block", 275, 209 },
        { "Favorites",          266, 16  },
        { "Wait",               271, 20  },
        { "Journal",            270, 36  },
        { "Toggle POV",         273, 33  },
        { "Tween Menu",         277, 15  },
    };
    double res = -1.0;
    if (ctrl && ctrl[0]) {
        for (size_t i = 0; i < sizeof(kmap) / sizeof(kmap[0]); i++) {
            if (strcasecmp(ctrl, kmap[i].name) == 0) {
                res = (dev_type == 2) ? (double)kmap[i].gamepad : (double)kmap[i].keyboard;
                break;
            }
        }
    }
    skse_gfx_set_number(c, ret, res);
}

static void gfx_fn_GetMappedControl(CPU *c, uint32_t params) {
    uint32_t ret = G32(params + 0x00u);
    uint32_t movie = G32(params + 0x04u);
    if (ret) skse_gfx_set_string(c, movie, ret, "");
}

static void gfx_fn_GetLastControl(CPU *c, uint32_t params) {
    uint32_t ret = G32(params + 0x00u);
    uint32_t movie = G32(params + 0x04u);
    if (ret) skse_gfx_set_string(c, movie, ret, "");
}

static void gfx_fn_GetLastKeycode(CPU *c, uint32_t params) {
    uint32_t ret = G32(params + 0x00u);
    if (ret) skse_gfx_set_number(c, ret, 0.0);
}

static void gfx_fn_GetModList(CPU *c, uint32_t params) {
    uint32_t ret = G32(params + 0x00u);
    uint32_t movie = G32(params + 0x04u);
    if (!ret || !movie) return;
    create_array(c, movie, ret);
    uint32_t dh = G32(TESV_DATAHANDLER_PTR);
    if (!dh) return;
    uint32_t tmp = gmalloc(16);
    if (!tmp) return;
    memset(MEM + tmp, 0, 16);
    uint32_t node = dh + 0x694u;
    int guard = 0;
    while (node && guard++ < 512) {
        uint32_t mod_info = G32(node + 0u);
        if (mod_info) {
            uint8_t idx = MEM[mod_info + 0x40Cu];
            if (idx != 0xFFu) {
                const char *fname = GSTR(mod_info + 0x20u);
                if (fname && fname[0]) {
                    skse_gfx_set_string(c, movie, tmp, fname);
                    skse_gfx_push_back(c, ret, tmp);
                    skse_gfx_release_val(c, tmp);
                }
            }
        }
        node = G32(node + 4u);
    }
    gfree(tmp);
}

static void gfx_fn_GetPluginInfo(CPU *c, uint32_t params) {
    uint32_t ret = G32(params + 0x00u);
    if (ret) skse_gfx_release_val(c, ret);
}

static void gfx_fn_StoreIndices(CPU *c, uint32_t params) {
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    if (argc < 2 || !args) return;
    const char *key = gfx_val_string(args + 0u);
    uint32_t arr_val = args + 16u;
    if (gfx_val_type(arr_val) != SKSE_GFX_ARRAY) return;
    uint32_t sz = skse_gfx_get_array_size(c, arr_val);
    if (sz > 32) sz = 32;
    double vals[32];
    uint32_t tmp = gmalloc(16);
    if (!tmp) return;
    for (uint32_t i = 0; i < sz; i++) {
        memset(MEM + tmp, 0, 16);
        skse_gfx_get_element(c, arr_val, i, tmp);
        vals[i] = gfx_val_number(tmp);
        skse_gfx_release_val(c, tmp);
    }
    gfree(tmp);
    skse_store_indices(key, vals, (int)sz);
}

static void gfx_fn_LoadIndices(CPU *c, uint32_t params) {
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    uint32_t movie = G32(params + 0x04u);
    if (argc < 2 || !args || !movie) return;
    const char *key = gfx_val_string(args + 0u);
    uint32_t arr_val = args + 16u;
    if (gfx_val_type(arr_val) != SKSE_GFX_ARRAY) return;
    double vals[32];
    int n = skse_load_indices(key, vals, 32);
    if (n <= 0) return;
    uint32_t tmp = gmalloc(16);
    if (!tmp) return;
    memset(MEM + tmp, 0, 16);
    for (int i = 0; i < n; i++) {
        skse_gfx_set_number(c, tmp, vals[i]);
        skse_gfx_push_back(c, arr_val, tmp);
        skse_gfx_release_val(c, tmp);
    }
    gfree(tmp);
}

static void gfx_fn_ExtendForm(CPU *c, uint32_t params) {
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    uint32_t movie = G32(params + 0x04u);
    if (argc < 2 || !args || !movie) return;
    uint32_t form_id = (uint32_t)gfx_val_number(args + 0u);
    uint32_t obj = args + 16u;
    uint32_t form = skse_lookup_form_by_id(c, form_id);
    if (!form) return;

    uint32_t tmp = gmalloc(16);
    if (!tmp) return;
    memset(MEM + tmp, 0, 16);

    uint8_t ftype = MEM[form + 0x12u];
    uint32_t flags = G32(form + 0x08u);
    uint32_t fid = G32(form + 0x0Cu);
    set_member_number(c, obj, tmp, "formType", (double)ftype);
    set_member_number(c, obj, tmp, "formId", (double)fid);
    set_member_number(c, obj, tmp, "flags", (double)flags);

    const char *name = skse_form_get_name(form);
    if (name && name[0]) {
        set_member_string(c, movie, obj, tmp, "name", name);
    }
    uint32_t gv_args[1] = { form };
    uint32_t value = skse_call_cdecl(c, TESV_FORM_GOLD_VALUE, 1, gv_args);
    set_member_number(c, obj, tmp, "value", (double)(int32_t)value);
    gfree(tmp);
}

static void gfx_fn_ExtendData(CPU *c, uint32_t params) {
    (void)c;
    uint32_t argc = G32(params + 0x14u);
    uint32_t args = G32(params + 0x10u);
    uint32_t movie = G32(params + 0x04u);
    if (argc < 1 || !args || !movie) return;
    uint32_t b_extend = (gfx_val_type(args) == SKSE_GFX_BOOL) ? (MEM[args + 8u] != 0) : 1;
    (void)b_extend;
    // ExtendForm handles item object enrichment dynamically when SkyUI inspects selected/entry objects.
}

static void gfx_fn_Noop(CPU *c, uint32_t params) {
    (void)c; (void)params;
}

static void gfx_fn_ReturnZero(CPU *c, uint32_t params) {
    uint32_t ret = G32(params + 0x00u);
    if (ret) skse_gfx_set_number(c, ret, 0.0);
}

static void register_gfx_table(void) {
    if (g_gfx_func_count > 0) return;
    const SKSEGFxEntry table[] = {
        { "Log", gfx_fn_Log },
        { "AllowTextInput", gfx_fn_AllowTextInput },
        { "SendModEvent", gfx_fn_SendModEvent },
        { "CloseMenu", gfx_fn_CloseMenu },
        { "OpenMenu", gfx_fn_OpenMenu },
        { "GetMappedKey", gfx_fn_GetMappedKey },
        { "GetMappedControl", gfx_fn_GetMappedControl },
        { "GetLastControl", gfx_fn_GetLastControl },
        { "GetLastKeycode", gfx_fn_GetLastKeycode },
        { "GetModList", gfx_fn_GetModList },
        { "GetPluginInfo", gfx_fn_GetPluginInfo },
        { "GetINISetting", gfx_fn_ReturnZero },
        { "SetINISetting", gfx_fn_Noop },
        { "StoreIndices", gfx_fn_StoreIndices },
        { "LoadIndices", gfx_fn_LoadIndices },
        { "ForceContainerCategorization", gfx_fn_Noop },
        { "EnableMapMenuMouseWheel", gfx_fn_Noop },
        { "ExtendData", gfx_fn_ExtendData },
        { "ExtendForm", gfx_fn_ExtendForm },
        { "ExtendAlchemyCategories", gfx_fn_Noop },
        { "RequestActorValues", gfx_fn_Noop },
        { "RequestActivePlayerEffects", gfx_fn_Noop },
        { "StartRemapMode", gfx_fn_Noop },
    };
    int n = (int)(sizeof(table) / sizeof(table[0]));
    if (n > MAX_GFX_FUNCTIONS) n = MAX_GFX_FUNCTIONS;
    for (int i = 0; i < n; i++) g_gfx_funcs[i] = table[i];
    g_gfx_func_count = n;
}

static void ensure_gfx_handlers(void) {
    register_gfx_table();
    if (!g_gfx_vtbl_va) {
        g_gfx_vtbl_va = gmalloc(8);
        P32(g_gfx_vtbl_va + 0, SKSE_THUNK_GFX_DTOR);
        P32(g_gfx_vtbl_va + 4, SKSE_THUNK_GFX_CALL);
    }
    for (int i = 0; i < g_gfx_func_count; i++) {
        if (!g_gfx_handler_objs[i]) {
            uint32_t obj = gmalloc(8);
            if (obj) {
                P32(obj + 0, g_gfx_vtbl_va);
                P32(obj + 4, 0x00100000u); // large static refCount so GFx GC never frees it
                g_gfx_handler_objs[i] = obj;
            }
        }
    }
}

void skse_scaleform_call_thunk(CPU *c) {
    uint32_t params = ARG(c, 0);
    if (!params || !MEM) {
        RET(c, 0, 1);
        return;
    }
    uint32_t fn_id = G32(params + 0x18u);
    if (fn_id < (uint32_t)g_gfx_func_count && g_gfx_funcs[fn_id].fn) {
        g_gfx_funcs[fn_id].fn(c, params);
    }
    RET(c, 0, 1);
}

static void insert_translation_w(CPU *c, uint32_t translator,
                                 const uint16_t *key_u16, size_t key_len,
                                 const uint16_t *val_u16, size_t val_len) {
    if (!c || !MEM || !translator || !key_u16 || !key_len) return;
    if (!val_u16) val_len = 0;
    uint32_t kbytes = (uint32_t)((key_len + 1u) * 2u);
    uint32_t vbytes = (uint32_t)((val_len + 1u) * 2u);
    uint32_t total = 8u + kbytes + vbytes;
    uint32_t mem = gmalloc(total);
    if (!mem) return;

    uint32_t key_fs = mem + 0u;
    uint32_t val_fs = mem + 4u;
    uint32_t key_va = mem + 8u;
    uint32_t val_va = mem + 8u + kbytes;
    P32(key_fs, 0u);
    P32(val_fs, 0u);
    memcpy(MEM + key_va, key_u16, key_len * 2u);
    MEM[key_va + key_len * 2u] = 0;
    MEM[key_va + key_len * 2u + 1u] = 0;
    if (val_len > 0) memcpy(MEM + val_va, val_u16, val_len * 2u);
    MEM[val_va + val_len * 2u] = 0;
    MEM[val_va + val_len * 2u + 1u] = 0;

    uint32_t kargs[3] = { key_fs, key_va, 0u };
    skse_call_cdecl(c, TESV_BSFIXEDSTRINGW_CTOR, 3, kargs);
    uint32_t vargs[3] = { val_fs, val_va, 0u };
    skse_call_cdecl(c, TESV_BSFIXEDSTRINGW_CTOR, 3, vargs);

    uint32_t iargs[2] = { key_fs, val_fs };
    skse_call_thiscall(c, TESV_TRANSLATION_INSERT, translator + 0x10u, 2, iargs);

    skse_call_thiscall(c, TESV_BSFIXEDSTRINGW_REL, val_fs, 0, NULL);
    skse_call_thiscall(c, TESV_BSFIXEDSTRINGW_REL, key_fs, 0, NULL);
    gfree(mem);
}

static size_t decode_to_utf16(const uint8_t *raw, size_t len, uint16_t **out_buf) {
    *out_buf = NULL;
    if (!raw || !len) return 0;

    // UTF-16LE with BOM
    if (len >= 2 && raw[0] == 0xFF && raw[1] == 0xFE) {
        size_t n = (len - 2) / 2;
        uint16_t *u = malloc((n + 1) * sizeof(uint16_t));
        if (!u) return 0;
        for (size_t i = 0; i < n; i++) {
            u[i] = (uint16_t)raw[2 + i * 2] | ((uint16_t)raw[2 + i * 2 + 1] << 8);
        }
        u[n] = 0;
        *out_buf = u;
        return n;
    }
    // UTF-16BE with BOM
    if (len >= 2 && raw[0] == 0xFE && raw[1] == 0xFF) {
        size_t n = (len - 2) / 2;
        uint16_t *u = malloc((n + 1) * sizeof(uint16_t));
        if (!u) return 0;
        for (size_t i = 0; i < n; i++) {
            u[i] = ((uint16_t)raw[2 + i * 2] << 8) | (uint16_t)raw[2 + i * 2 + 1];
        }
        u[n] = 0;
        *out_buf = u;
        return n;
    }
    // BOM-less UTF-16LE heuristic (ASCII '$' in low byte, 0 in high byte)
    if (len >= 4 && (len % 2) == 0 && raw[1] == 0 && raw[3] == 0) {
        size_t n = len / 2;
        uint16_t *u = malloc((n + 1) * sizeof(uint16_t));
        if (!u) return 0;
        for (size_t i = 0; i < n; i++) {
            u[i] = (uint16_t)raw[i * 2] | ((uint16_t)raw[i * 2 + 1] << 8);
        }
        u[n] = 0;
        *out_buf = u;
        return n;
    }

    // UTF-8 (with optional EF BB BF BOM) -> UTF-16 code units
    size_t pos = (len >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF) ? 3 : 0;
    uint16_t *u = malloc((len - pos + 1) * sizeof(uint16_t));
    if (!u) return 0;
    size_t out_n = 0;
    while (pos < len) {
        uint8_t b = raw[pos++];
        uint32_t cp = b;
        if ((b & 0x80u) == 0) {
            cp = b;
        } else if ((b & 0xE0u) == 0xC0u && pos < len) {
            cp = ((uint32_t)(b & 0x1Fu) << 6) | (raw[pos++] & 0x3Fu);
        } else if ((b & 0xF0u) == 0xE0u && pos + 1 < len) {
            cp = ((uint32_t)(b & 0x0Fu) << 12) | ((uint32_t)(raw[pos] & 0x3Fu) << 6) | (raw[pos + 1] & 0x3Fu);
            pos += 2;
        } else if ((b & 0xF8u) == 0xF0u && pos + 2 < len) {
            cp = ((uint32_t)(b & 0x07u) << 18) | ((uint32_t)(raw[pos] & 0x3Fu) << 12) |
                 ((uint32_t)(raw[pos + 1] & 0x3Fu) << 6) | (raw[pos + 2] & 0x3Fu);
            pos += 3;
        }
        if (cp <= 0xFFFFu) {
            u[out_n++] = (uint16_t)cp;
        } else {
            cp -= 0x10000u;
            u[out_n++] = (uint16_t)(0xD800u + (cp >> 10));
            u[out_n++] = (uint16_t)(0xDC00u + (cp & 0x3FFu));
        }
    }
    u[out_n] = 0;
    *out_buf = u;
    return out_n;
}

int skse_load_translation_file_host(CPU *c, uint32_t translator, const char *host_path) {
    if (!c || !MEM || !translator || !host_path || !host_path[0]) return 0;
    FILE *f = fopen(host_path, "rb");
    if (!f) return 0;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return 0; }
    long fsz = ftell(f);
    if (fsz <= 0 || fsz > 4 * 1024 * 1024 || fseek(f, 0, SEEK_SET) != 0) {
        fclose(f);
        return 0;
    }
    uint8_t *raw = malloc((size_t)fsz);
    if (!raw) { fclose(f); return 0; }
    size_t got = fread(raw, 1, (size_t)fsz, f);
    fclose(f);

    uint16_t *u16 = NULL;
    size_t ulen = decode_to_utf16(raw, got, &u16);
    free(raw);
    if (!u16 || ulen == 0) { free(u16); return 0; }

    int count = 0;
    size_t i = 0;
    while (i < ulen) {
        size_t line_start = i;
        while (i < ulen && u16[i] != '\r' && u16[i] != '\n') i++;
        size_t line_end = i;
        while (i < ulen && (u16[i] == '\r' || u16[i] == '\n')) i++;

        if (line_end <= line_start) continue;
        if (u16[line_start] == 0xFEFFu) line_start++;
        if (line_start >= line_end || u16[line_start] != '$') continue;

        size_t tab = line_start;
        while (tab < line_end && u16[tab] != '\t') tab++;
        if (tab >= line_end || tab == line_start) continue;

        size_t key_end = tab;
        while (key_end > line_start && u16[key_end - 1] == ' ') key_end--;
        size_t val_start = tab + 1;
        while (val_start < line_end && u16[val_start] == '\t') val_start++;

        insert_translation_w(c, translator, u16 + line_start, key_end - line_start,
                             u16 + val_start, line_end - val_start);
        count++;
    }
    free(u16);
    return count;
}

static const char *current_game_language(void) {
    if (MEM) {
        uint32_t s_va = G32(TESV_SLANGUAGE_PTR);
        if (s_va > 0x10000u && s_va < 0xF0000000u) {
            const char *lang = GSTR(s_va);
            if (lang && lang[0]) return lang;
        }
    }
    return "ENGLISH";
}

static int ends_with_ci(const char *s, const char *suffix) {
    if (!s || !suffix) return 0;
    size_t sl = strlen(s), sufl = strlen(suffix);
    if (sl < sufl) return 0;
    return strcasecmp(s + sl - sufl, suffix) == 0;
}

static void parse_guest_translation_path(CPU *c, uint32_t translator, const char *guest_rel_path) {
    if (!c || !MEM || !translator || !guest_rel_path || !guest_rel_path[0]) return;
    uint32_t stream = skse_form_alloc(c, 0x28u);
    if (!stream) return;
    memset(MEM + stream, 0, 0x28u);
    uint32_t path_va = skse_guest_cstr(guest_rel_path);
    uint32_t ctor_args[3] = { path_va, 0u, 0u };
    skse_call_thiscall(c, TESV_BSRES_STREAM_CTOR, stream, 3, ctor_args);
    P32(stream + 0x00u, TESV_BSRES_STREAM_VTBL0);
    P32(stream + 0x20u, TESV_BSRES_STREAM_VTBL20);

    uint32_t buf = gmalloc(0x2A0u);
    if (buf) {
        memset(MEM + buf, 0, 0x2A0u);
        P32(buf + 0x200u, 0u);
        P32(buf + 0x204u, stream + 0x20u);
        uint32_t pargs[1] = { buf };
        skse_call_thiscall(c, TESV_PARSE_TRANSLATION, translator, 1, pargs);
        gfree(buf);
    }

    uint32_t one = 1u;
    skse_call_vtable(c, stream + 0x20u, 0u, 1, &one);
}

static void load_bsa_plugin_translations(CPU *c) {
    if (!c || !MEM || !g_scaleform_translator || g_bsa_trans_loaded) return;
    g_bsa_trans_loaded = 1;

    const char *user_dir = getenv("SKYRIM_USER_DIR");
    if (!user_dir || !user_dir[0]) user_dir = getenv("FNV_USER_DIR");
    const char *root = getenv("SKYRIM_ROOT");
    if (!root || !root[0]) root = getenv("FNV_ROOT");
    char plugins_path[1024];
    if (user_dir && user_dir[0]) {
        snprintf(plugins_path, sizeof(plugins_path), "%s/LocalAppData/Skyrim/plugins.txt", user_dir);
    } else if (root && root[0]) {
        snprintf(plugins_path, sizeof(plugins_path), "%s/UserDocuments/LocalAppData/Skyrim/plugins.txt", root);
    } else {
        return;
    }
    FILE *f = fopen(plugins_path, "r");
    if (!f) return;

    const char *lang = current_game_language();
    int is_en = (strcasecmp(lang, "ENGLISH") == 0);
    static const char * const kBaseMasters[] = {
        "Skyrim", "Update", "Dawnguard", "HearthFires", "Dragonborn"
    };

    char line[512];
    while (fgets(line, sizeof(line), f)) {
        line[strcspn(line, "\r\n")] = '\0';
        char *p = line;
        while (*p == ' ' || *p == '\t' || *p == '*') p++;
        if (!p[0] || p[0] == '#') continue;
        char *dot = strrchr(p, '.');
        if (!dot || (strcasecmp(dot, ".esp") != 0 && strcasecmp(dot, ".esm") != 0 && strcasecmp(dot, ".esl") != 0)) {
            continue;
        }
        *dot = '\0';
        int is_base = 0;
        for (size_t k = 0; k < sizeof(kBaseMasters) / sizeof(kBaseMasters[0]); k++) {
            if (strcasecmp(p, kBaseMasters[k]) == 0) { is_base = 1; break; }
        }
        if (is_base || !p[0]) continue;

        char guest_path[512];
        if (!is_en) {
            int n = snprintf(guest_path, sizeof(guest_path), "Interface\\Translations\\%s_ENGLISH.txt", p);
            if (n > 0 && (size_t)n < sizeof guest_path)
                parse_guest_translation_path(c, g_scaleform_translator, guest_path);
        }
        int n = snprintf(guest_path, sizeof(guest_path), "Interface\\Translations\\%s_%s.txt", p, lang);
        if (n > 0 && (size_t)n < sizeof guest_path)
            parse_guest_translation_path(c, g_scaleform_translator, guest_path);
    }
    fclose(f);
}

void skse_hook_scaleform_translator(CPU *c) {
    if (!c || !MEM) return;
    // At L_a61341 (right after g_a64f50), R_EBP holds BSScaleformTranslator*
    uint32_t translator = REG(c, 20); // R_EBP
    if (translator <= 0x10000u || translator >= 0xF0000000u) return;
    g_scaleform_translator = translator;

    const char *lang = current_game_language();
    char lang_suf[96];
    snprintf(lang_suf, sizeof(lang_suf), "_%s.txt", lang);
    int is_en = (strcasecmp(lang, "ENGLISH") == 0);

    typedef struct { char name[256]; char path[1024]; } TransFile;
    TransFile files[256];
    int nfiles = 0;

    if (mod_vfs_is_active()) {
        size_t cnt = 0;
        const ModVFSDirEntry *entries = mod_vfs_dir_entries("interface/translations", &cnt);
        for (size_t i = 0; entries && i < cnt && nfiles < 256; i++) {
            if (entries[i].is_dir || !entries[i].name || !entries[i].real_path) continue;
            snprintf(files[nfiles].name, sizeof(files[nfiles].name), "%s", entries[i].name);
            snprintf(files[nfiles].path, sizeof(files[nfiles].path), "%s", entries[i].real_path);
            nfiles++;
        }
    } else {
        const char *root = getenv("SKYRIM_ROOT");
        if (!root || !root[0]) root = getenv("FNV_ROOT");
        if (root && root[0]) {
            char dir_path[1024];
            snprintf(dir_path, sizeof(dir_path), "%s/Data/Interface/Translations", root);
            DIR *d = opendir(dir_path);
            if (d) {
                struct dirent *de;
                while ((de = readdir(d)) != NULL && nfiles < 256) {
                    if (de->d_name[0] == '.') continue;
                    if (!ends_with_ci(de->d_name, ".txt")) continue;
                    snprintf(files[nfiles].name, sizeof(files[nfiles].name), "%s", de->d_name);
                    int written = snprintf(files[nfiles].path, sizeof(files[nfiles].path), "%s/%s", dir_path, de->d_name);
                    if (written < 0 || (size_t)written >= sizeof(files[nfiles].path)) continue;
                    nfiles++;
                }
                closedir(d);
            }
        }
    }

    int loaded_entries = 0, loaded_files = 0;
    for (int pass = 0; pass < 2; pass++) {
        if (pass == 0 && is_en) continue;
        const char *suf = (pass == 0) ? "_ENGLISH.txt" : lang_suf;
        for (int i = 0; i < nfiles; i++) {
            if (!ends_with_ci(files[i].name, suf)) continue;
            if (strncasecmp(files[i].name, "Translate_", 10) == 0) continue;
            int n = skse_load_translation_file_host(c, translator, files[i].path);
            if (n > 0) {
                loaded_entries += n;
                loaded_files++;
            }
        }
    }
    fprintf(stderr, "[skse] loaded %d Scaleform translation entries from %d loose file(s) (lang=%s)\n",
            loaded_entries, loaded_files, lang);
}

void skse_hook_scaleform_load_movie(CPU *c) {
    if (!c || !MEM) return;
    if (g_scaleform_translator && !g_bsa_trans_loaded && G32(TESV_DATAHANDLER_PTR)) {
        load_bsa_plugin_translations(c);
    }
    // At L_a60f16 (right before CALL 0x00926020 _root.InitExtensions), ESI holds GFxMovieView *
    uint32_t movie = REG(c, 24); // R_ESI
    if (!movie) return;

    ensure_gfx_handlers();
    uint32_t mem = gmalloc(48);
    if (!mem) return;
    memset(MEM + mem, 0, 48);
    uint32_t skse_obj = mem + 0u;
    uint32_t ver_obj  = mem + 16u;
    uint32_t tmp_val  = mem + 32u;

    create_object(c, movie, skse_obj);
    if (gfx_val_type(skse_obj) == SKSE_GFX_OBJECT) {
        create_object(c, movie, ver_obj);
        if (gfx_val_type(ver_obj) == SKSE_GFX_OBJECT) {
            set_member_number(c, ver_obj, tmp_val, "major", (double)SKSE_VERSION_MAJOR);
            set_member_number(c, ver_obj, tmp_val, "minor", (double)SKSE_VERSION_MINOR);
            set_member_number(c, ver_obj, tmp_val, "beta",  (double)SKSE_VERSION_BETA);
            set_member_number(c, ver_obj, tmp_val, "releaseIdx", (double)SKSE_VERSION_RELEASE_IDX);
            skse_gfx_set_member(c, skse_obj, "version", ver_obj);
            skse_gfx_release_val(c, ver_obj);
        }

        for (int i = 0; i < g_gfx_func_count; i++) {
            if (!g_gfx_handler_objs[i]) continue;
            memset(MEM + tmp_val, 0, 16);
            uint32_t cf_args[3] = { tmp_val, g_gfx_handler_objs[i], (uint32_t)i };
            skse_call_vtable(c, movie, 0x3c, 3, cf_args);
            skse_gfx_set_member(c, skse_obj, g_gfx_funcs[i].name, tmp_val);
            skse_gfx_release_val(c, tmp_val);
        }

        skse_gfx_set_var(c, movie, "_global.skse", skse_obj);
        skse_gfx_release_val(c, skse_obj);

        g_log_movies_count++;
        if (g_log_movies_count <= 5) {
            fprintf(stderr, "[skse] injected _global.skse into GFxMovieView %#x (#%d)\n",
                    movie, g_log_movies_count);
        }
    }
    gfree(mem);
}

int skse_scaleform_invoke_from_events(CPU *c, const char *menu_name, const char *target,
                                      int argc, const SKSEEventArg *args) {
    if (!c || !MEM || !menu_name || !target || !target[0]) return 0;
    uint32_t movie = skse_get_movie_view(c, menu_name);
    if (!movie) return 0;

    uint32_t buf = (argc > 0) ? gmalloc((uint32_t)(argc * 16)) : 0;
    if (argc > 0 && !buf) return 0;
    if (buf) memset(MEM + buf, 0, (size_t)argc * 16u);

    for (int i = 0; i < argc; i++) {
        uint32_t v = buf + (uint32_t)(i * 16);
        switch (args[i].kind) {
        case SKSE_ARG_BOOL:
            skse_gfx_set_bool(c, v, args[i].i32);
            break;
        case SKSE_ARG_INT:
            skse_gfx_set_number(c, v, (double)args[i].i32);
            break;
        case SKSE_ARG_FLOAT:
            skse_gfx_set_number(c, v, (double)args[i].f32);
            break;
        case SKSE_ARG_STRING:
            skse_gfx_set_string(c, movie, v, args[i].str);
            break;
        case SKSE_ARG_FORM:
            skse_gfx_set_number(c, v, (double)args[i].form_id);
            break;
        default:
            break;
        }
    }

    int ok = skse_gfx_invoke_args(c, movie, target, buf, (uint32_t)argc);
    for (int i = 0; i < argc; i++) {
        skse_gfx_release_val(c, buf + (uint32_t)(i * 16));
    }
    if (buf) gfree(buf);
    return ok;
}
