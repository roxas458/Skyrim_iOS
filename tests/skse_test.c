#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#include "host.h"
#include "mod_vfs.h"
#include "skse_guest.h"
#include "skse_events.h"
#include "skse_papyrus.h"
#include "skse_papyrus_internal.h"
#include "skse_scaleform.h"
#include "skse_json.h"
#include "skse_cosave.h"

int mod_vfs_is_active(void) { return 0; }
int mod_vfs_resolve(const char *rel, char *out, size_t cap, time_t *mtime) {
    (void)rel; (void)out; (void)cap; (void)mtime;
    return 0;
}
const ModVFSDirEntry *mod_vfs_dir_entries(const char *rel, size_t *out_count) {
    (void)rel;
    if (out_count) *out_count = 0;
    return NULL;
}

uint8_t *MEM = NULL;
static uint32_t g_heap_ptr = 0x02000000u;

uint32_t gmalloc(uint32_t sz) {
    if (!sz) sz = 4;
    sz = (sz + 15u) & ~15u;
    if (g_heap_ptr + sz >= 0x03F00000u) return 0;
    uint32_t p = g_heap_ptr;
    g_heap_ptr += sz;
    memset(MEM + p, 0, sz);
    return p;
}

void gfree(uint32_t ptr) {
    (void)ptr;
}

/* Satisfy upstream/recomp/rt_dispatch.c symbols */
const uint32_t rt_fn_addr[] = { 0 };
const GuestFn rt_fn_ptr[]   = { NULL };
const int rt_fn_count       = 0;

void rt_trap(CPU *c, int code, uint32_t addr) {
    (void)c;
    fprintf(stderr, "FATAL rt_trap code=%d addr=%#x\n", code, addr);
    abort();
}

/* Mock VM/GFx Guest Addresses */
#define MOCK_VM_VA            0x01800000u
#define MOCK_REG_VA           0x01801000u
#define MOCK_REG_VTBL_VA      0x01802000u
#define MOCK_REG_REGFORM_VA   0x00F10020u
#define MOCK_REG_GETCLS_VA    0x00F10028u
#define MOCK_REG_CREATEOBJ_VA 0x00F10050u
#define MOCK_REG_CREATEARR_VA 0x00F10054u
#define MOCK_REG_REGFN_VA     0x00F1005Cu
#define MOCK_REG_RESOLVE_VA   0x00F1006Cu
#define MOCK_REG_QUEUEEV_VA   0x00F1008Cu
#define MOCK_REG_HANDLEPOL_VA 0x00F100B0u
#define MOCK_REG_BINDPOL_VA   0x00F100B8u
#define MOCK_POLICY_VA        0x01803000u
#define MOCK_POLICY_VTBL_VA   0x01803100u
#define MOCK_POLICY_GETH_VA   0x00F10110u
#define MOCK_BINDPOL_VA       0x01803200u
#define MOCK_TYPED_TI_BASE    0x01804000u

#define MOCK_MOVIE_VA         0x01810000u
#define MOCK_MOVIE_VTBL_VA    0x01810200u
#define MOCK_GFX_CREATESTR_VA 0x00F2002Cu
#define MOCK_GFX_CREATEOBJ_VA 0x00F20034u
#define MOCK_GFX_CREATEARR_VA 0x00F20038u
#define MOCK_GFX_CREATEFN_VA  0x00F2003Cu
#define MOCK_GFX_SETVAR_VA    0x00F20040u
#define MOCK_GFX_GETVAR_VA    0x00F20044u
#define MOCK_GFX_IFACE_VA     0x01810400u

#define MOCK_PLAYER_FORM_VA   0x01820000u
#define MOCK_RING_FORM_VA     0x01820100u

/* Recorded Mock State */
#define TEST_MAX_FNS 4096
typedef struct {
    char cls[64];
    char name[64];
    uint32_t fn_obj;
    uint32_t is_static;
    uint32_t nargs;
} MockRegFn;

static MockRegFn g_mock_fns[TEST_MAX_FNS];
static int       g_mock_fn_count = 0;

typedef struct {
    uint64_t handle;
    char name[64];
    int argc;
    uint32_t types[16];
    int32_t ints[16];
    float floats[16];
    char strs[16][128];
} MockQueuedEvent;

static MockQueuedEvent g_queued[32];
static int             g_queued_count = 0;

typedef struct {
    char name[64];
    uint32_t type;
    double num;
    char str[128];
    uint32_t handler_fn_id;
} MockGFxMember;

typedef struct {
    uint32_t data_id;
    MockGFxMember members[64];
    int member_count;
} MockGFxObj;

static MockGFxObj g_gfx_objs[32];
static int        g_gfx_obj_count = 0;
static uint32_t   g_global_skse_obj_data = 0;

typedef struct {
    char key[64];
    char val[128];
} MockTransEntry;

static MockTransEntry g_trans[32];
static int            g_trans_count = 0;

static uint32_t g_pack_form_count = 0;
static uint32_t g_pack_alias_count = 0;
static uint32_t g_pack_refalias_count = 0;
static uint32_t g_mock_deletethis_count = 0;
static uint32_t g_mock_resetai_count = 0;
static uint32_t g_mock_ni_update_count = 0;
static uint32_t g_mock_ni_root_va = 0;
static uint32_t g_mock_reg_form_count = 0;
static uint32_t g_mock_handle_target_va = 0;
static double   g_mock_magicka_cost = 42.5;
static uint32_t g_mock_savegame_count = 0;
static char     g_mock_savegame_last[64] = "";
static uint32_t g_mock_loadgame_count = 0;
static char     g_mock_loadgame_last[64] = "";

/* Mock counters / targets for remaining Phase 4B/4C + CustomMenu/Event tests */
static uint32_t g_mock_custom_menu_reg_count = 0;
static uint32_t g_mock_menu_creator_va = 0;
static uint32_t g_mock_uimsg_count = 0;
static uint32_t g_mock_uimsg_last_type = 0;
static int      g_mock_custom_menu_open = 0;
static char     g_mock_loadmovie_last[128] = "";
static uint32_t g_mock_tint_update_count = 0;
static uint32_t g_mock_ov_hp_arr = 0;
static uint32_t g_mock_ov_hp_cnt = 0;
static uint32_t g_mock_fg_headpart_count = 0;
static uint32_t g_mock_fg_last_old_hp = 0;
static uint32_t g_mock_fg_last_new_hp = 0;
static uint32_t g_mock_fg_weight_count = 0;
static float    g_mock_fg_weight_delta = 0.0f;
static uint32_t g_mock_fg_regen_count = 0;
static uint32_t g_mock_thirdperson_count = 0;
static uint32_t g_mock_fg_reset_expr_count = 0;
static uint32_t g_mock_hair_update_count = 0;
static float    g_mock_hair_rgb[3] = { 0.0f, 0.0f, 0.0f };
static uint32_t g_mock_created_ench_va = 0;
static uint32_t g_mock_created_ench_fn = 0;
static uint32_t g_mock_ench_eff_cnt = 0;
static uint32_t g_mock_ench_mgef0 = 0;
static float    g_mock_ench_mag0 = 0.0f;
static uint32_t g_mock_ench_area0 = 0;
static uint32_t g_mock_ench_dur0 = 0;
static uint32_t g_mock_texset_calls = 0;
static uint32_t g_mock_texset_last_bs = 0;
static uint32_t g_mock_script_ctor_calls = 0;
static uint32_t g_mock_script_init_calls = 0;
static uint32_t g_mock_script_run_calls = 0;
static uint32_t g_mock_script_dtor_calls = 0;
static uint32_t g_mock_script_ctx_seen = 0;
static uint32_t g_mock_script_target_seen = 0;
static char     g_mock_script_last_cmd[128] = "";

#define MOCK_DELETE_THIS_VA   0x00F11004u
#define MOCK_NI_UPDATE_VA     0x00F11010u
#define MOCK_GET_NI_ROOT_VA   0x00F11014u
#define MOCK_GHEAP_ALLOC_VA   0x00F11020u
#define MOCK_GET_FG_NINODE_VA 0x00F11024u
#define MOCK_GET_FG_ANIM_VA   0x00F11028u
#define MOCK_NI_AS_GEOM_VA    0x00F11030u
#define MOCK_NI_GET_GDATA_VA  0x00F11034u
#define MOCK_MAT_UPDATE_VA    0x00F11038u
#define MOCK_FG_ANIM_DATA_VA  0x01840100u
#define MOCK_FG_NINODE_VA     0x01840200u

static MockGFxObj *find_gfx_obj(uint32_t data_id) {
    for (int i = 0; i < g_gfx_obj_count; i++) {
        if (g_gfx_objs[i].data_id == data_id) return &g_gfx_objs[i];
    }
    return NULL;
}

static const MockRegFn *find_reg_fn(const char *cls, const char *name) {
    for (int i = 0; i < g_mock_fn_count; i++) {
        if (strcasecmp(g_mock_fns[i].cls, cls) == 0 &&
            strcasecmp(g_mock_fns[i].name, name) == 0) {
            return &g_mock_fns[i];
        }
    }
    return NULL;
}

extern void rt_call(CPU *c, uint32_t a);

void rt_fallback(CPU *c, uint32_t a) {
    if (a == SKSE_RET_THUNK) {
        return;
    } else if (a == TESV_FORMHEAP_ALLOC) {
        uint32_t sz = ARG(c, 0);
        uint32_t p = gmalloc(sz);
        RET(c, p, 3);
    } else if (a == TESV_FORMHEAP_FREE) {
        RET(c, 0, 2);
    } else if (a == TESV_BSFIXEDSTRING_CTOR) {
        uint32_t fs_ptr = REG(c, R_ECX);
        uint32_t cstr_va = ARG(c, 0);
        const char *s = cstr_va ? GSTR(cstr_va) : "";
        P32(fs_ptr, skse_guest_cstr(s));
        RET(c, fs_ptr, 1);
    } else if (a == TESV_BSFIXEDSTRING_RELEASE) {
        RET(c, 0, 0);
    } else if (a == TESV_NATIVE_FN_CTOR) {
        uint32_t obj = REG(c, R_ECX);
        uint32_t fn_va  = ARG(c, 0);
        uint32_t cls_va = ARG(c, 1);
        uint32_t is_st  = ARG(c, 2);
        uint32_t nargs  = ARG(c, 3);
        P32(obj + 0x04u, fn_va);
        P32(obj + 0x08u, cls_va);
        P32(obj + 0x10u, is_st);
        P32(obj + 0x1Cu, nargs);
        if (nargs > 0) {
            P32(obj + 0x18u, gmalloc(nargs * 8u));
        }
        RET(c, obj, 4);
    } else if (a == TESV_FRAME_PAGE_OFFSET) {
        RET(c, 0, 1);
    } else if (a == TESV_FRAME_GET_ARG) {
        uint32_t frame = ARG(c, 0);
        uint32_t idx   = ARG(c, 1);
        /* Test frame stores pointer table of VMValue* at frame+0x10 */
        uint32_t arr = G32(frame + 0x10u);
        uint32_t val_va = arr ? G32(arr + idx * 4u) : 0u;
        RET(c, val_va, 3);
    } else if (a == TESV_VMVALUE_ASSIGN) {
        uint32_t dst = REG(c, R_ECX);
        uint32_t src = ARG(c, 0);
        if (dst && src) {
            P32(dst + 0u, G32(src + 0u));
            P32(dst + 4u, G32(src + 4u));
        }
        RET(c, dst, 1);
    } else if (a == TESV_VMVALUE_DESTROY) {
        RET(c, 0, 0);
    } else if (a == TESV_LOOKUP_FORM_BY_ID) {
        uint32_t fid = ARG(c, 0);
        uint32_t f = 0;
        if (fid == 0x14u) f = MOCK_PLAYER_FORM_VA;
        else if (fid == 0x00012345u) f = MOCK_RING_FORM_VA;
        SETREG(c, R_EAX, f); /* __cdecl */
    } else if (a == TESV_FORM_GOLD_VALUE) {
        uint32_t form = ARG(c, 0);
        SETREG(c, R_EAX, (form == MOCK_RING_FORM_VA) ? 250u : 0u);
    } else if (a == TESV_VMGET_FORM_TYPEINFO) {
        uint32_t out = ARG(c, 0);
        if (out) P32(out, 0x00001000u);
        SETREG(c, R_EAX, 1u);
    } else if (a == TESV_VMUNPACK_FORM) {
        uint32_t vm_val = ARG(c, 0);
        uint32_t obj = vm_val ? G32(vm_val + 4u) : 0u;
        /* Mock VM object at +0x18 holds TESForm* */
        uint32_t form = obj ? G32(obj + 0x18u) : 0u;
        SETREG(c, R_EAX, form);
    } else if (a == TESV_VMPACK_FORM || a == TESV_VMPACK_ALIAS || a == TESV_VMPACK_REFALIAS) {
        if (a == TESV_VMPACK_REFALIAS) g_pack_refalias_count++;
        else if (a == TESV_VMPACK_ALIAS) g_pack_alias_count++;
        else g_pack_form_count++;
        uint32_t out_val = ARG(c, 0);
        uint32_t form    = ARG(c, 1);
        uint32_t obj     = gmalloc(0x20u);
        P32(obj + 0x18u, form);
        if (out_val) {
            P32(out_val + 0u, (a == TESV_VMPACK_REFALIAS) ? (MOCK_TYPED_TI_BASE + 0x89u * 8u) : 0x00001000u);
            P32(out_val + 4u, obj);
        }
        SETREG(c, R_EAX, 1u);
    } else if (a == MOCK_REG_REGFORM_VA) {
        g_mock_reg_form_count++;
        RET(c, 0u, 2);
    } else if (a == MOCK_REG_GETCLS_VA) {
        uint32_t ft  = ARG(c, 0);
        uint32_t out = ARG(c, 1);
        uint32_t ti  = MOCK_TYPED_TI_BASE + (ft & 0xFFu) * 8u;
        P32(ti + 4u, skse_guest_cstr("MockFormType"));
        if (out) P32(out, ti);
        RET(c, 1u, 2);
    } else if (a == MOCK_REG_HANDLEPOL_VA) {
        RET(c, MOCK_POLICY_VA, 0);
    } else if (a == MOCK_REG_BINDPOL_VA) {
        RET(c, MOCK_BINDPOL_VA, 0);
    } else if (a == MOCK_POLICY_GETH_VA) {
        uint32_t form_type = ARG(c, 0);
        uint32_t form_ptr  = ARG(c, 1);
        SETREG(c, R_EDX, form_type);
        RET(c, form_ptr, 2);
    } else if (a == MOCK_REG_RESOLVE_VA) {
        uint32_t out_obj = ARG(c, 3);
        if (out_obj) P32(out_obj, 0u);
        RET(c, 0u, 4);
    } else if (a == MOCK_REG_CREATEOBJ_VA) {
        uint32_t out_obj = ARG(c, 1);
        uint32_t obj = gmalloc(0x20u);
        P32(obj + 0x04u, 1u);
        if (out_obj) P32(out_obj, obj);
        RET(c, 1u, 2);
    } else if (a == TESV_OBJBIND_BINDOBJECT) {
        uint32_t p_obj     = ARG(c, 0);
        uint32_t obj       = p_obj ? G32(p_obj) : 0u;
        uint32_t handle_lo = ARG(c, 1);
        if (obj) P32(obj + 0x18u, handle_lo);
        RET(c, 1u, 3);
    } else if (a == TESV_VMVALUE_SETIDENT) {
        uint32_t val = REG(c, R_ECX);
        uint32_t p_obj = ARG(c, 0);
        uint32_t obj = p_obj ? G32(p_obj) : 0u;
        if (val) P32(val + 4u, obj);
        if (obj) P32(obj + 0x04u, G32(obj + 0x04u) + 1u);
        RET(c, 1u, 1);
    } else if (a == TESV_VMIDENT_DECREF) {
        uint32_t obj = REG(c, R_ECX);
        uint32_t rc = obj ? G32(obj + 0x04u) : 0u;
        if (rc > 0u) { rc--; P32(obj + 0x04u, rc); }
        RET(c, rc, 0);
    } else if (a == TESV_VMIDENT_DTOR) {
        RET(c, 0u, 0);
    } else if (a == MOCK_REG_CREATEARR_VA) {
        uint32_t len = ARG(c, 1);
        uint32_t out = ARG(c, 2);
        uint32_t arr = gmalloc(0x14u + len * 8u);
        P32(arr + 0x00u, 1u);
        P32(arr + 0x08u, len);
        if (out) P32(out, arr);
        RET(c, 1u, 3);
    } else if (a == MOCK_REG_REGFN_VA) {
        uint32_t fn_obj = ARG(c, 0);
        if (g_mock_fn_count < TEST_MAX_FNS) {
            MockRegFn *m = &g_mock_fns[g_mock_fn_count++];
            uint32_t fn_va  = G32(fn_obj + 0x04u);
            uint32_t cls_va = G32(fn_obj + 0x08u);
            snprintf(m->cls, sizeof(m->cls), "%s", cls_va ? GSTR(cls_va) : "");
            snprintf(m->name, sizeof(m->name), "%s", fn_va ? GSTR(fn_va) : "");
            m->fn_obj = fn_obj;
            m->is_static = G32(fn_obj + 0x10u);
            m->nargs = G32(fn_obj + 0x1Cu) & 0xFFFFu;
        }
        RET(c, 0, 1);
    } else if (a == MOCK_REG_QUEUEEV_VA) {
        uint32_t h_lo   = ARG(c, 0);
        uint32_t h_hi   = ARG(c, 1);
        uint32_t fs_va  = ARG(c, 2);
        uint32_t fnargs = ARG(c, 3);
        uint32_t dst_arr = gmalloc(16u);
        uint32_t copy_fn = G32(G32(fnargs) + 4u);
        /* Invoke IFunctionArguments::Copy(dst_arr) via skse_call_thiscall */
        skse_call_thiscall(c, copy_fn, fnargs, 1, &dst_arr);
        if (g_queued_count < 32) {
            MockQueuedEvent *q = &g_queued[g_queued_count++];
            memset(q, 0, sizeof(*q));
            q->handle = ((uint64_t)h_hi << 32) | h_lo;
            uint32_t nm = fs_va ? G32(fs_va) : 0u;
            snprintf(q->name, sizeof(q->name), "%s", nm ? GSTR(nm) : "");
            q->argc = (int)G32(dst_arr + 0u);
            uint32_t data = G32(dst_arr + 4u);
            for (int i = 0; i < q->argc && i < 16; i++) {
                uint32_t tp = G32(data + (uint32_t)(i * 8));
                uint32_t vv = G32(data + (uint32_t)(i * 8 + 4));
                q->types[i] = tp;
                if (tp == SKSE_VM_INT || tp == SKSE_VM_BOOL) q->ints[i] = (int32_t)vv;
                else if (tp == SKSE_VM_FLOAT) memcpy(&q->floats[i], &vv, 4);
                else if (tp == SKSE_VM_STRING && vv) snprintf(q->strs[i], 128, "%s", GSTR(vv));
            }
        }
        RET(c, 0, 4);
    } else if (a == TESV_BSSCRA_RESIZE_VMVAL) {
        uint32_t arr = REG(c, R_ECX);
        uint32_t cnt = ARG(c, 0);
        P32(arr + 0u, cnt);
        P32(arr + 4u, cnt ? gmalloc(cnt * 8u) : 0u);
        RET(c, 1u, 1);
    } else if (a == MOCK_GFX_CREATESTR_VA) {
        uint32_t val  = ARG(c, 0);
        uint32_t cstr = ARG(c, 1);
        P32(val + 0u, MOCK_GFX_IFACE_VA);
        P32(val + 4u, SKSE_GFX_STRING);
        P32(val + 8u, cstr);
        RET(c, 0, 2);
    } else if (a == MOCK_GFX_CREATEOBJ_VA) {
        uint32_t out = ARG(c, 0);
        uint32_t id = (uint32_t)(0x5000u + g_gfx_obj_count);
        g_gfx_objs[g_gfx_obj_count++].data_id = id;
        P32(out + 0u, MOCK_GFX_IFACE_VA);
        P32(out + 4u, SKSE_GFX_OBJECT);
        P32(out + 8u, id);
        RET(c, 0, 4);
    } else if (a == MOCK_GFX_CREATEARR_VA) {
        uint32_t out = ARG(c, 0);
        uint32_t id = (uint32_t)(0x6000u + g_gfx_obj_count);
        g_gfx_objs[g_gfx_obj_count++].data_id = id;
        P32(out + 0u, MOCK_GFX_IFACE_VA);
        P32(out + 4u, SKSE_GFX_ARRAY);
        P32(out + 8u, id);
        RET(c, 0, 1);
    } else if (a == MOCK_GFX_CREATEFN_VA) {
        uint32_t out = ARG(c, 0);
        uint32_t fn_id = ARG(c, 2);
        P32(out + 0u, MOCK_GFX_IFACE_VA);
        P32(out + 4u, SKSE_GFX_OBJECT);
        P32(out + 8u, 0x7000u + fn_id);
        RET(c, 0, 3);
    } else if (a == MOCK_GFX_SETVAR_VA) {
        uint32_t path_va = ARG(c, 0);
        uint32_t val_va  = ARG(c, 1);
        if (path_va && strcmp(GSTR(path_va), "_global.skse") == 0) {
            g_global_skse_obj_data = G32(val_va + 8u);
        }
        RET(c, 1u, 3);
    } else if (a == MOCK_GFX_GETVAR_VA) {
        uint32_t out_val = ARG(c, 0);
        uint32_t path_va = ARG(c, 1);
        if (out_val && path_va && strcmp(GSTR(path_va), "_root.QuestJournalFader.Menu_mc.SKYUI_VERSION_MAJOR") == 0) {
            double v = 5.0;
            P32(out_val + 0u, MOCK_GFX_IFACE_VA);
            P32(out_val + 4u, SKSE_GFX_NUMBER);
            memcpy(MEM + out_val + 8u, &v, 8);
            RET(c, 1u, 2);
        } else {
            RET(c, 0u, 2);
        }
    } else if (a == TESV_GFX_SET_MEMBER) {
        uint32_t data = ARG(c, 0);
        uint32_t k_va = ARG(c, 1);
        uint32_t v_va = ARG(c, 2);
        MockGFxObj *o = find_gfx_obj(data);
        if (o && k_va && o->member_count < 64) {
            MockGFxMember *mb = &o->members[o->member_count++];
            memset(mb, 0, sizeof(*mb));
            snprintf(mb->name, sizeof(mb->name), "%s", GSTR(k_va));
            mb->type = G32(v_va + 4u);
            if (mb->type == SKSE_GFX_NUMBER) memcpy(&mb->num, MEM + v_va + 8u, 8);
            else if (mb->type == SKSE_GFX_OBJECT) {
                uint32_t d = G32(v_va + 8u);
                if (d >= 0x7000u && d < 0x7100u) mb->handler_fn_id = d - 0x7000u;
                else mb->num = (double)d;
            }
        }
        RET(c, 1u, 4);
    } else if (a == TESV_GFX_OBJECT_RELEASE) {
        RET(c, 0u, 2);
    } else if (a == TESV_BSFIXEDSTRINGW_CTOR) {
        uint32_t out_va  = ARG(c, 0);
        uint32_t wstr_va = ARG(c, 1);
        size_t len = 0;
        while (len < 256 && (MEM[wstr_va + len * 2] || MEM[wstr_va + len * 2 + 1])) len++;
        uint32_t copy = gmalloc((uint32_t)((len + 1u) * 2u));
        memcpy(MEM + copy, MEM + wstr_va, (len + 1u) * 2u);
        P32(out_va, copy);
        SETREG(c, R_EAX, out_va);
    } else if (a == TESV_BSFIXEDSTRINGW_REL) {
        /* no-op __thiscall RET 0 */
    } else if (a == TESV_TRANSLATION_INSERT) {
        uint32_t key_fs = ARG(c, 0);
        uint32_t val_fs = ARG(c, 1);
        uint32_t kw = key_fs ? G32(key_fs) : 0u;
        uint32_t vw = val_fs ? G32(val_fs) : 0u;
        if (kw && vw && g_trans_count < 32) {
            MockTransEntry *t = &g_trans[g_trans_count++];
            size_t i = 0;
            while (i < 63 && (MEM[kw + i * 2] || MEM[kw + i * 2 + 1])) { t->key[i] = (char)MEM[kw + i * 2]; i++; }
            t->key[i] = '\0';
            i = 0;
            while (i < 127 && (MEM[vw + i * 2] || MEM[vw + i * 2 + 1])) { t->val[i] = (char)MEM[vw + i * 2]; i++; }
            t->val[i] = '\0';
        }
        RET(c, 0u, 2);
    } else if (a == TESV_FORMLIST_GETAT) {
        uint32_t flist = REG(c, R_ECX);
        uint32_t idx   = ARG(c, 0);
        uint32_t cnt   = flist ? G32(flist + 0x1Cu) : 0u;
        uint32_t data  = flist ? G32(flist + 0x14u) : 0u;
        uint32_t out   = (idx < cnt && data) ? G32(data + idx * 4u) : 0u;
        RET(c, out, 1);
    } else if (a == TESV_FORMLIST_ADDFORM) {
        uint32_t flist = REG(c, R_ECX);
        uint32_t form  = ARG(c, 0);
        if (flist && form) {
            uint32_t cnt  = G32(flist + 0x1Cu);
            uint32_t data = G32(flist + 0x14u);
            if (data && cnt < 16u) {
                P32(data + cnt * 4u, form);
                P32(flist + 0x1Cu, cnt + 1u);
            }
        }
        SETREG(c, R_EAX, 1u);
    } else if (a == TESV_RTDYNAMICCAST) {
        uint32_t ptr = ARG(c, 0);
        uint32_t to_rtti = ARG(c, 3);
        uint32_t out = 0u;
        if (ptr && (to_rtti == TESV_RTTI_TESWeightForm || to_rtti == TESV_RTTI_MagicItem ||
                    to_rtti == TESV_RTTI_TESLeveledList || to_rtti == TESV_RTTI_TESAttackDamageForm ||
                    to_rtti == TESV_RTTI_TESFullName || to_rtti == TESV_RTTI_TESModel ||
                    to_rtti == TESV_RTTI_TESEnchantableForm ||
                    to_rtti == TESV_RTTI_BGSBipedObjectForm ||
                    to_rtti == TESV_RTTI_TESContainer)) {
            out = ptr + 0x200u; /* Mock subobject stored alongside form */
        }
        SETREG(c, R_EAX, out);
    } else if (a == TESV_FORM_TO_KEYWORDFORM) {
        uint32_t form = ARG(c, 0);
        SETREG(c, R_EAX, form ? (form + 0x240u) : 0u);
    } else if (a == TESV_QUEST_GETALIAS) {
        uint32_t q = REG(c, R_ECX);
        uint32_t aid = ARG(c, 0);
        uint32_t entries = q ? G32(q + 0x30u) : 0u;
        uint32_t cnt = q ? G32(q + 0x38u) : 0u;
        RET(c, (entries && aid < cnt) ? G32(entries + aid * 4u) : 0u, 1);
    } else if (a == TESV_OBJREF_GETDISPLAYNAME) {
        RET(c, skse_guest_cstr("Mock Display Name"), 0);
    } else if (a == 0x00406EF0u) {
        /* MagicItem::CalculateMagickaCost returns float in ST0 (__thiscall RET 4) */
        memcpy(c->r + 4352, &g_mock_magicka_cost, sizeof(g_mock_magicka_cost));
        RET(c, 0u, 1);
    } else if (a == 0x00451980u) {
        /* TESForm::TempClone (__thiscall (unk0, unk1) RET 8) */
        uint32_t src = REG(c, R_ECX);
        uint32_t clone = src ? gmalloc(0x80u) : 0u;
        if (clone) memcpy(MEM + clone, MEM + src, 0x80u);
        RET(c, clone, 2);
    } else if (a == 0x0040A8A0u) {
        /* BaseExtraList::GetByType(uint8 type) RET 4 */
        uint32_t list = REG(c, R_ECX);
        uint8_t want = (uint8_t)ARG(c, 0);
        uint32_t node = list ? G32(list) : 0u;
        uint32_t hit = 0u;
        while (node > 0x10000u && node < 0xF0000000u) {
            uint32_t vt = G32(node);
            uint8_t t = 0u;
            if (vt == 0x01079D4Cu) t = 0x15u;
            else if (vt == 0x010791C8u) t = 0x16u;
            else if (vt == 0x010791D8u) t = 0x17u;
            else if (vt == 0x010791F8u) t = 0x25u;
            else if (vt == 0x01079228u) t = 0x28u;
            else if (vt == 0x01079308u) t = 0x3Eu;
            else if (vt == 0x01079928u) t = 0x36u;
            else if (vt == 0x01079328u) t = 0x4Au;
            else if (vt == 0x01079AB8u) t = 0x88u;
            else if (vt == 0x01079528u) t = 0x99u;
            else if (vt == 0x01079318u) t = 0x9Bu;
            if (t == want) { hit = node; break; }
            node = G32(node + 4u);
        }
        RET(c, hit, 1);
    } else if (a == 0x0040A790u) {
        /* BaseExtraList::Add(BSExtraData*) RET 4 */
        uint32_t list = REG(c, R_ECX);
        uint32_t node = ARG(c, 0);
        if (list && node) {
            P32(node + 4u, G32(list));
            P32(list, node);
        }
        RET(c, 1u, 1);
    } else if (a == 0x00A48D60u) {
        uint32_t sz = ARG(c, 0);
        RET(c, gmalloc(sz), 3);
    } else if (a == 0x004951F0u) {
        /* LookupReferenceByHandle(uint32 *handle, TESObjectREFR **out) cdecl */
        uint32_t hptr = ARG(c, 0);
        uint32_t outp = ARG(c, 1);
        uint32_t h = hptr ? G32(hptr) : 0u;
        uint32_t ok = 0u;
        if (h == 0x00100001u && g_mock_handle_target_va) {
            uint32_t rc = G32(g_mock_handle_target_va + 0x18u);
            P32(g_mock_handle_target_va + 0x18u, rc + 1u);
            if (outp) P32(outp, g_mock_handle_target_va);
            ok = 1u;
        }
        SETREG(c, R_EAX, ok);
    } else if (a == MOCK_DELETE_THIS_VA) {
        g_mock_deletethis_count++;
        RET(c, 0u, 0);
    } else if (a == 0x006BE790u) {
        g_mock_resetai_count++;
        RET(c, 0u, 2);
    } else if (a == 0x004DA760u) {
        RET(c, 1u, 0);
    } else if (a == 0x006AA190u) {
        uint32_t perk = ARG(c, 0);
        RET(c, (perk && G32(perk + 0x08u) == 0x1111u) ? 1u : 0u, 1);
    } else if (a == MOCK_NI_UPDATE_VA) {
        g_mock_ni_update_count++;
        RET(c, 0u, 2);
    } else if (a == MOCK_GET_NI_ROOT_VA) {
        RET(c, g_mock_ni_root_va, 1);
    } else if (a == 0x006814D0u) {
        uint32_t nm_va = ARG(c, 0);
        g_mock_savegame_count++;
        snprintf(g_mock_savegame_last, sizeof(g_mock_savegame_last), "%s", nm_va ? GSTR(nm_va) : "");
        RET(c, 1u, 3);
    } else if (a == 0x006821C0u) {
        uint32_t nm_va = ARG(c, 0);
        g_mock_loadgame_count++;
        snprintf(g_mock_loadgame_last, sizeof(g_mock_loadgame_last), "%s", nm_va ? GSTR(nm_va) : "");
        RET(c, 1u, 4);
    } else if (a == TESV_MENUMANAGER_REGISTER) {
        g_mock_custom_menu_reg_count++;
        g_mock_menu_creator_va = ARG(c, 1);
        RET(c, 0u, 2);
    } else if (a == MOCK_GHEAP_ALLOC_VA) {
        RET(c, gmalloc(ARG(c, 0)), 2);
    } else if (a == TESV_IMENU_CTOR) {
        uint32_t im = REG(c, R_ECX);
        if (im) P32(im + 0x14u, 0x12u);
        RET(c, im, 0);
    } else if (a == TESV_SCALEFORM_LOADMOVIE) {
        uint32_t pview  = ARG(c, 1);
        uint32_t swf_va = ARG(c, 2);
        snprintf(g_mock_loadmovie_last, sizeof(g_mock_loadmovie_last), "%s", swf_va ? GSTR(swf_va) : "");
        if (pview) P32(pview, MOCK_MOVIE_VA);
        RET(c, 1u, 5);
    } else if (a == TESV_UIMESSAGE_ADD) {
        uint32_t fs = ARG(c, 0);
        uint32_t tp = ARG(c, 1);
        const char *nm = (fs && G32(fs)) ? GSTR(G32(fs)) : "";
        g_mock_uimsg_count++;
        g_mock_uimsg_last_type = tp;
        if (strcasecmp(nm, "CustomMenu") == 0) g_mock_custom_menu_open = (tp == 1u);
        RET(c, 0u, 3);
    } else if (a == TESV_MENUMANAGER_IS_OPEN) {
        uint32_t fs = ARG(c, 0);
        const char *nm = (fs && G32(fs)) ? GSTR(G32(fs)) : "";
        RET(c, (strcasecmp(nm, "CustomMenu") == 0 && g_mock_custom_menu_open) ? 1u : 0u, 1);
    } else if (a == 0x0087EE70u) {
        g_mock_tint_update_count++;
        SETREG(c, R_EAX, 0u);
    } else if (a == 0x005682F0u) {
        SETREG(c, R_EAX, g_mock_ov_hp_cnt);
    } else if (a == 0x00568280u) {
        SETREG(c, R_EAX, g_mock_ov_hp_arr);
    } else if (a == 0x005AA4E0u) {
        g_mock_fg_headpart_count++;
        g_mock_fg_last_old_hp = ARG(c, 1);
        g_mock_fg_last_new_hp = ARG(c, 2);
        SETREG(c, R_EAX, 0u);
    } else if (a == MOCK_GET_FG_NINODE_VA) {
        RET(c, MOCK_FG_NINODE_VA, 0);
    } else if (a == MOCK_GET_FG_ANIM_VA) {
        RET(c, MOCK_FG_ANIM_DATA_VA, 0);
    } else if (a == 0x005A8270u) {
        uint32_t db = ARG(c, 2);
        memcpy(&g_mock_fg_weight_delta, &db, 4);
        g_mock_fg_weight_count++;
        RET(c, 0u, 3);
    } else if (a == 0x005AA210u) {
        g_mock_fg_regen_count++;
        SETREG(c, R_EAX, 0u);
    } else if (a == 0x00730EE0u) {
        g_mock_thirdperson_count++;
        RET(c, 0u, 1);
    } else if (a == 0x0059DB90u) {
        g_mock_fg_reset_expr_count++;
        RET(c, 0u, 2);
    } else if (a == 0x005A9A60u) {
        uint32_t rgb_va = ARG(c, 1);
        if (rgb_va) memcpy(g_mock_hair_rgb, MEM + rgb_va, 12u);
        g_mock_hair_update_count++;
        SETREG(c, R_EAX, 0u);
    } else if (a == 0x00689D30u || a == 0x00689D80u) {
        uint32_t arr = ARG(c, 0);
        g_mock_created_ench_fn = a;
        g_mock_ench_eff_cnt = arr ? G32(arr + 0x08u) : 0u;
        uint32_t items = arr ? G32(arr + 0x00u) : 0u;
        if (items && g_mock_ench_eff_cnt > 0u) {
            uint32_t m = G32(items + 0x00u);
            memcpy(&g_mock_ench_mag0, &m, 4);
            g_mock_ench_area0 = G32(items + 0x04u);
            g_mock_ench_dur0  = G32(items + 0x08u);
            g_mock_ench_mgef0 = G32(items + 0x0Cu);
        }
        RET(c, g_mock_created_ench_va, 1);
    } else if (a == 0x00413220u) {
        /* BaseExtraList::SetExtraEnchantment(EnchantmentItem*, uint16 maxCharge, uint8 flag) RET 0xC */
        uint32_t list = REG(c, R_ECX);
        uint32_t ench = ARG(c, 0);
        uint32_t mc   = ARG(c, 1);
        uint32_t fl   = ARG(c, 2);
        if (list) {
            uint32_t ex = gmalloc(0x10u);
            P32(ex + 0x00u, 0x01079318u);
            P32(ex + 0x08u, ench);
            MEM[ex + 0x0Cu] = (uint8_t)(mc & 0xFFu);
            MEM[ex + 0x0Du] = (uint8_t)((mc >> 8) & 0xFFu);
            MEM[ex + 0x0Eu] = (uint8_t)(fl & 0xFFu);
            P32(ex + 0x04u, G32(list));
            P32(list, ex);
        }
        RET(c, 1u, 3);
    } else if (a == MOCK_NI_AS_GEOM_VA) {
        RET(c, REG(c, R_ECX), 0);
    } else if (a == MOCK_NI_GET_GDATA_VA) {
        RET(c, 0x01841000u, 0);
    } else if (a == 0x0042A940u) {
        SETREG(c, R_EAX, 1u);
    } else if (a == 0x00502460u) {
        RET(c, 0x01842000u, 0);
    } else if (a == 0x00454EB0u) {
        RET(c, 1u, 0);
    } else if (a == 0x004B7A20u) {
        g_mock_texset_last_bs = ARG(c, 0);
        RET(c, REG(c, R_ECX), 1);
    } else if (a == MOCK_MAT_UPDATE_VA) {
        g_mock_texset_calls++;
        RET(c, 0u, 0);
    } else if (a == 0x00C89810u) {
        RET(c, 0u, 1);
    } else if (a == 0x00C89DD0u) {
        g_mock_texset_calls++;
        RET(c, 0u, 1);
    } else if (a == 0x0065CC00u) {
        /* CreateRefHandle(uint32 *outHandle, TESObjectREFR *ref) __cdecl */
        uint32_t out_h = ARG(c, 0);
        uint32_t refr  = ARG(c, 1);
        if (refr) {
            g_mock_handle_target_va = refr;
            P32(refr + 0x18u, 1u);
            if (out_h) P32(out_h, 0x00100001u);
        } else if (out_h) {
            P32(out_h, 0u);
        }
        SETREG(c, R_EAX, 0u);
    } else if (a == 0x005140C0u) {
        g_mock_script_ctor_calls++;
        RET(c, REG(c, R_ECX), 0);
    } else if (a == 0x00451D20u) {
        g_mock_script_init_calls++;
        RET(c, 0u, 0);
    } else if (a == 0x00514420u) {
        uint32_t cmd_va = ARG(c, 0);
        snprintf(g_mock_script_last_cmd, sizeof(g_mock_script_last_cmd), "%s", cmd_va ? GSTR(cmd_va) : "");
        RET(c, 0u, 1);
    } else if (a == 0x00515D60u) {
        uint32_t scr = REG(c, R_ECX);
        g_mock_script_ctx_seen = scr ? G32(scr + 0x3Cu) : 0u;
        g_mock_script_target_seen = ARG(c, 2);
        g_mock_script_run_calls++;
        RET(c, 1u, 3);
    } else if (a == 0x005166B0u) {
        g_mock_script_dtor_calls++;
        RET(c, 0u, 0);
    } else if (a == 0x00848820u) {
        /* ConsoleLog::Print(ConsoleLog *this, const char *fmt, ...) __cdecl */
        uint32_t clog = ARG(c, 0);
        uint32_t fmt  = ARG(c, 1);
        uint32_t msg  = ARG(c, 2);
        if (clog && fmt && msg && strcmp(GSTR(fmt), "%s") == 0) {
            size_t len = strnlen(GSTR(msg), 0x3ffu);
            memmove(MEM + clog + 1, GSTR(msg), len);
            MEM[clog + 1 + len] = 0;
        }
        SETREG(c, R_EAX, 0u);
    } else {
        fprintf(stderr, "Unexpected guest call %#x\n", a);
        abort();
    }
}

static void init_mock_guest(CPU *c) {
    memset(c, 0, sizeof(*c));
    SETREG(c, R_ESP, 0x01F00000u);

    P32(TESV_SKYRIMVM_PTR, MOCK_VM_VA);
    P32(MOCK_VM_VA + TESV_SKYRIMVM_REG_OFF, MOCK_REG_VA);
    P32(MOCK_REG_VA + 0x00u, MOCK_REG_VTBL_VA);
    P32(MOCK_REG_VTBL_VA + 0x20u, MOCK_REG_REGFORM_VA);
    P32(MOCK_REG_VTBL_VA + 0x28u, MOCK_REG_GETCLS_VA);
    P32(MOCK_REG_VTBL_VA + 0x50u, MOCK_REG_CREATEOBJ_VA);
    P32(MOCK_REG_VTBL_VA + 0x54u, MOCK_REG_CREATEARR_VA);
    P32(MOCK_REG_VTBL_VA + 0x5Cu, MOCK_REG_REGFN_VA);
    P32(MOCK_REG_VTBL_VA + 0x6Cu, MOCK_REG_RESOLVE_VA);
    P32(MOCK_REG_VTBL_VA + 0x8Cu, MOCK_REG_QUEUEEV_VA);
    P32(MOCK_REG_VTBL_VA + 0xB0u, MOCK_REG_HANDLEPOL_VA);
    P32(MOCK_REG_VTBL_VA + 0xB8u, MOCK_REG_BINDPOL_VA);
    P32(MOCK_POLICY_VA + 0x00u, MOCK_POLICY_VTBL_VA);
    P32(MOCK_POLICY_VTBL_VA + 0x10u, MOCK_POLICY_GETH_VA);

    /* Movie vtable */
    P32(MOCK_MOVIE_VA + 0x00u, MOCK_MOVIE_VTBL_VA);
    P32(MOCK_MOVIE_VTBL_VA + 0x2Cu, MOCK_GFX_CREATESTR_VA);
    P32(MOCK_MOVIE_VTBL_VA + 0x34u, MOCK_GFX_CREATEOBJ_VA);
    P32(MOCK_MOVIE_VTBL_VA + 0x38u, MOCK_GFX_CREATEARR_VA);
    P32(MOCK_MOVIE_VTBL_VA + 0x3Cu, MOCK_GFX_CREATEFN_VA);
    P32(MOCK_MOVIE_VTBL_VA + 0x40u, MOCK_GFX_SETVAR_VA);
    P32(MOCK_MOVIE_VTBL_VA + 0x44u, MOCK_GFX_GETVAR_VA);

    /* Player + test misc ring form */
    P32(TESV_PLAYER_PTR, MOCK_PLAYER_FORM_VA);
    P32(MOCK_PLAYER_FORM_VA + 0x0Cu, 0x14u);
    MEM[MOCK_PLAYER_FORM_VA + 0x12u] = 0x3Eu;

    P32(MOCK_RING_FORM_VA + 0x0Cu, 0x00012345u);
    MEM[MOCK_RING_FORM_VA + 0x12u] = 0x1Du; /* ARMO -> has TESFullName at +0x18 */
    P32(MOCK_RING_FORM_VA + 0x18u, skse_guest_cstr("Golden Ring of Testing"));

    /* Mock INISettingCollection (iMinMemoryPageSize, iMaxAllocatedMemoryBytes, fUpdateBudgetMS) */
    uint32_t ini_col = gmalloc(0x120u);
    P32(TESV_INISETTINGCOLL_PTR, ini_col);
    uint32_t s_min_page = gmalloc(12u), s_max_mem = gmalloc(12u), s_budget = gmalloc(12u);
    P32(s_min_page + 4u, 128u);
    P32(s_min_page + 8u, skse_guest_cstr("iMinMemoryPageSize:Papyrus"));
    P32(s_max_mem + 4u, 76800u);
    P32(s_max_mem + 8u, skse_guest_cstr("iMaxAllocatedMemoryBytes:Papyrus"));
    float f_budget = 1.2f;
    uint32_t f_budget_bits = 0; memcpy(&f_budget_bits, &f_budget, 4);
    P32(s_budget + 4u, f_budget_bits);
    P32(s_budget + 8u, skse_guest_cstr("fUpdateBudgetMS:Papyrus"));
    uint32_t n2 = gmalloc(8u), n3 = gmalloc(8u);
    P32(ini_col + TESV_INICOLL_LIST_OFF + 0u, s_min_page);
    P32(ini_col + TESV_INICOLL_LIST_OFF + 4u, n2);
    P32(n2 + 0u, s_max_mem);
    P32(n2 + 4u, n3);
    P32(n3 + 0u, s_budget);
    P32(n3 + 4u, 0u);

    /* Mock INIPrefSettingCollection (bFloatPointRenderTarget, sTest) */
    uint32_t pref_col = gmalloc(0x120u);
    P32(TESV_INIPREFCOLL_PTR, pref_col);
    uint32_t s_bflag = gmalloc(12u), s_str = gmalloc(12u);
    MEM[s_bflag + 4u] = 1u;
    P32(s_bflag + 8u, skse_guest_cstr("bFloatPointRenderTarget:Display"));
    P32(s_str + 4u, skse_guest_cstr("ok"));
    P32(s_str + 8u, skse_guest_cstr("sTest:General"));
    uint32_t pn2 = gmalloc(8u);
    P32(pref_col + TESV_INICOLL_LIST_OFF + 0u, s_bflag);
    P32(pref_col + TESV_INICOLL_LIST_OFF + 4u, pn2);
    P32(pn2 + 0u, s_str);
    P32(pn2 + 4u, 0u);

    /* Mock MenuManager + menuTable at +0xA4 ("Journal Menu" in non-zero bucket #5) */
    uint32_t mm = gmalloc(0x100u);
    P32(TESV_MENUMANAGER_PTR, mm);
    uint32_t menu_entries = gmalloc(8u * 16u);
    P32(mm + 0xA4u + 0x04u, 8u);
    P32(mm + 0xA4u + 0x18u, menu_entries);
    uint32_t journal_imenu = gmalloc(0x20u);
    P32(journal_imenu + 0x08u, MOCK_MOVIE_VA);
    uint32_t b5 = menu_entries + 5u * 16u;
    P32(b5 + 0x00u, skse_guest_cstr("Journal Menu"));
    P32(b5 + 0x04u, journal_imenu);
    P32(b5 + 0x0Cu, 1u);
}

static uint32_t make_vm_val_int(int32_t v) {
    uint32_t p = gmalloc(8u);
    P32(p + 0u, SKSE_VM_INT);
    P32(p + 4u, (uint32_t)v);
    return p;
}

static uint32_t make_vm_val_float(float v) {
    uint32_t p = gmalloc(8u);
    uint32_t bits = 0u;
    memcpy(&bits, &v, 4);
    P32(p + 0u, SKSE_VM_FLOAT);
    P32(p + 4u, bits);
    return p;
}

static uint32_t make_vm_val_bool(int v) {
    uint32_t p = gmalloc(8u);
    P32(p + 0u, SKSE_VM_BOOL);
    P32(p + 4u, v ? 1u : 0u);
    return p;
}

static uint32_t make_vm_val_str(const char *s) {
    uint32_t p = gmalloc(8u);
    P32(p + 0u, SKSE_VM_STRING);
    P32(p + 4u, skse_guest_cstr(s));
    return p;
}

static uint32_t make_vm_val_obj_handle(uint64_t handle, uint32_t form) {
    uint32_t obj = gmalloc(0x20u);
    P32(obj + 0x10u, (uint32_t)(handle & 0xffffffffu));
    P32(obj + 0x14u, (uint32_t)(handle >> 32));
    P32(obj + 0x18u, form);
    uint32_t v = gmalloc(8u);
    P32(v + 0u, 0x00001000u);
    P32(v + 4u, obj);
    return v;
}

static void call_papyrus(CPU *c, const char *cls, const char *name, uint32_t self_val,
                         int argc, const uint32_t *arg_vals, uint32_t out_res) {
    const MockRegFn *fn = find_reg_fn(cls, name);
    assert(fn != NULL && "Missing Papyrus registration");
    uint32_t frame = gmalloc(0x20u);
    uint32_t arr = gmalloc((uint32_t)((argc > 0 ? argc : 1) * 4));
    for (int i = 0; i < argc; i++) P32(arr + (uint32_t)(i * 4), arg_vals[i]);
    P32(frame + 0x10u, arr);
    memset(MEM + out_res, 0, 8u);

    uint32_t thunk_va = G32(G32(fn->fn_obj) + 0x58u);
    assert(thunk_va == SKSE_THUNK_PAPYRUS_RUN);
    uint32_t args[5] = { self_val, MOCK_REG_VA, 0u, out_res, frame };
    skse_call_thiscall(c, thunk_va, fn->fn_obj, 5, args);
}

int main(void) {
    MEM = calloc(1, 0x04000000u);
    assert(MEM != NULL);

    CPU cpu;
    init_mock_guest(&cpu);

    /* Guard CPU state preservation across nested rt_call */
    SETREG(&cpu, 12 /* R_EBX */, 0x12345678u);
    SETREG(&cpu, 28 /* R_EDI */, 0xCAFEBABEu);
    double sentinel_st0 = 3.25;
    memcpy(cpu.r + 4352, &sentinel_st0, sizeof(sentinel_st0));
    uint32_t sentinel_top = 2u;
    memcpy(cpu.r + 8900, &sentinel_top, sizeof(sentinel_top));

    /* 1. Papyrus registration (check no cap overflow and >= 165 functions) */
    uint32_t reg_ptr_slot = gmalloc(4u);
    P32(reg_ptr_slot, MOCK_REG_VA);
    SETREG(&cpu, 24 /* R_ESI */, reg_ptr_slot);
    skse_hook_register_papyrus(&cpu);
    assert(g_mock_reg_form_count == 10u);
    uint32_t fn_count = skse_papyrus_registered_count();
    printf("Registered %u Papyrus native functions\n", fn_count);
    /* SKSE_DUMP_REGISTRATIONS=<path> writes "Class<TAB>Function<TAB>isStatic<TAB>argc"
       for every binding, so tools can diff the registered surface against the
       signatures declared by the shipped .pex scripts. */
    const char *dump_path = getenv("SKSE_DUMP_REGISTRATIONS");
    if (dump_path && dump_path[0]) {
        FILE *df = fopen(dump_path, "w");
        if (df) {
            for (int i = 0; i < g_mock_fn_count; i++) {
                fprintf(df, "%s\t%s\t%u\t%u\n", g_mock_fns[i].cls, g_mock_fns[i].name,
                        g_mock_fns[i].is_static, g_mock_fns[i].nargs);
            }
            fclose(df);
        }
    }
    assert(fn_count >= 165u);
    assert(find_reg_fn("UICallback", "Send") != NULL);
    assert(find_reg_fn("ModEvent", "Send") != NULL);
    assert(find_reg_fn("UI", "InvokeString") != NULL);
    /* UI.Invoke and SKSE.GetScriptVersionRelease are Papyrus-implemented in the
       shipped SKSE 1.7.3 scripts, so no native binding may be registered. */
    assert(find_reg_fn("UI", "Invoke") == NULL);
    assert(find_reg_fn("SKSE", "GetScriptVersionRelease") == NULL);

    /* Verify CPU state untouched */
    assert(REG(&cpu, 12 /* R_EBX */) == 0x12345678u);
    assert(REG(&cpu, 28 /* R_EDI */) == 0xCAFEBABEu);
    double check_st0 = 0.0;
    memcpy(&check_st0, cpu.r + 4352, sizeof(check_st0));
    assert(fabs(check_st0 - 3.25) < 1e-9);
    uint32_t check_top = 0;
    memcpy(&check_top, cpu.r + 8900, sizeof(check_top));
    assert(check_top == 2u);

    /* 2. Execute SKSE, StringUtil, Math, Form, ModEvent through rt_call -> rt_skse_call */
    uint32_t res = gmalloc(8u);
    call_papyrus(&cpu, "SKSE", "GetVersion", 0, 0, NULL, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 1u);
    call_papyrus(&cpu, "SKSE", "GetVersionMinor", 0, 0, NULL, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 7u);
    call_papyrus(&cpu, "SKSE", "GetVersionBeta", 0, 0, NULL, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 3u);
    call_papyrus(&cpu, "SKSE", "GetVersionRelease", 0, 0, NULL, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 48u);

    /* StringUtil */
    uint32_t a_sub[3] = { make_vm_val_str("SkyUI_MCM"), make_vm_val_int(6), make_vm_val_int(3) };
    call_papyrus(&cpu, "StringUtil", "Substring", 0, 3, a_sub, res);
    assert(G32(res) == SKSE_VM_STRING && strcmp(GSTR(G32(res + 4)), "MCM") == 0);

    uint32_t a_find[3] = { make_vm_val_str("Skyrim_SKSE"), make_vm_val_str("skse"), make_vm_val_int(0) };
    call_papyrus(&cpu, "StringUtil", "Find", 0, 3, a_find, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 7u);

    /* Math */
    uint32_t a_sh[2] = { make_vm_val_int(5), make_vm_val_int(3) };
    call_papyrus(&cpu, "Math", "LeftShift", 0, 2, a_sh, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 40u);

    /* Utility.GetINI* against live in-memory INISettingCollection & INIPrefSettingCollection */
    uint32_t ini_min = make_vm_val_str("iMinMemoryPageSize:Papyrus");
    call_papyrus(&cpu, "Utility", "GetINIInt", 0, 1, &ini_min, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 128u);
    uint32_t ini_max = make_vm_val_str("iMaxAllocatedMemoryBytes:Papyrus");
    call_papyrus(&cpu, "Utility", "GetINIInt", 0, 1, &ini_max, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 76800u);
    uint32_t ini_flt = make_vm_val_str("fUpdateBudgetMS:Papyrus");
    call_papyrus(&cpu, "Utility", "GetINIFloat", 0, 1, &ini_flt, res);
    assert(G32(res) == SKSE_VM_FLOAT);
    float got_flt = 0.0f; uint32_t got_bits = G32(res + 4); memcpy(&got_flt, &got_bits, 4);
    assert(fabsf(got_flt - 1.2f) < 1e-4f);
    uint32_t ini_bool = make_vm_val_str("bFloatPointRenderTarget:Display");
    call_papyrus(&cpu, "Utility", "GetINIBool", 0, 1, &ini_bool, res);
    assert(G32(res) == SKSE_VM_BOOL && G32(res + 4) == 1u);
    uint32_t ini_str = make_vm_val_str("sTest:General");
    call_papyrus(&cpu, "Utility", "GetINIString", 0, 1, &ini_str, res);
    assert(G32(res) == SKSE_VM_STRING && strcmp(GSTR(G32(res + 4)), "ok") == 0);

    /* UI.GetInt -> skse_get_movie_view (MenuTable scan across non-zero buckets) */
    uint32_t ui_args[2] = {
        make_vm_val_str("Journal Menu"),
        make_vm_val_str("_root.QuestJournalFader.Menu_mc.SKYUI_VERSION_MAJOR")
    };
    call_papyrus(&cpu, "UI", "GetInt", 0, 2, ui_args, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 5u);

    /* Form.GetName / GetGoldValue */
    uint32_t ring_self = make_vm_val_obj_handle(0x1001ULL, MOCK_RING_FORM_VA);
    call_papyrus(&cpu, "Form", "GetName", ring_self, 0, NULL, res);
    assert(G32(res) == SKSE_VM_STRING && strcmp(GSTR(G32(res + 4)), "Golden Ring of Testing") == 0);
    call_papyrus(&cpu, "Form", "GetGoldValue", ring_self, 0, NULL, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 250u);

    /* 3. Form.RegisterForModEvent + ModEvent.Create/PushInt/PushString/Send */
    uint32_t sub_args[2] = { make_vm_val_str("SKI_ConfigInit"), make_vm_val_str("OnConfigInit") };
    call_papyrus(&cpu, "Form", "RegisterForModEvent", ring_self, 2, sub_args, res);
    assert(skse_events_mod_sub_count("SKI_ConfigInit") == 1);

    uint32_t ev_name_arg = make_vm_val_str("SKI_ConfigInit");
    call_papyrus(&cpu, "ModEvent", "Create", 0, 1, &ev_name_arg, res);
    int32_t ev_handle = (int32_t)G32(res + 4);
    assert(ev_handle > 0);

    uint32_t push1[2] = { make_vm_val_int(ev_handle), make_vm_val_int(42) };
    call_papyrus(&cpu, "ModEvent", "PushInt", 0, 2, push1, res);
    uint32_t push2[2] = { make_vm_val_int(ev_handle), make_vm_val_str("Journal Menu") };
    call_papyrus(&cpu, "ModEvent", "PushString", 0, 2, push2, res);
    uint32_t send_arg = make_vm_val_int(ev_handle);
    call_papyrus(&cpu, "ModEvent", "Send", 0, 1, &send_arg, res);
    assert(G32(res) == SKSE_VM_BOOL && G32(res + 4) == 1u);
    assert(g_queued_count == 1);
    assert(g_queued[0].handle == 0x1001ULL);
    assert(strcmp(g_queued[0].name, "OnConfigInit") == 0);
    assert(g_queued[0].argc == 2);
    assert(g_queued[0].types[0] == SKSE_VM_INT && g_queued[0].ints[0] == 42);
    assert(g_queued[0].types[1] == SKSE_VM_STRING && strcmp(g_queued[0].strs[1], "Journal Menu") == 0);

    /* 4. Form.RegisterForMenu + skse_hook_ui_message */
    uint32_t menu_arg = make_vm_val_str("InventoryMenu");
    call_papyrus(&cpu, "Form", "RegisterForMenu", ring_self, 1, &menu_arg, res);
    assert(skse_events_menu_sub_count("InventoryMenu") == 1);

    uint32_t ui_fs = gmalloc(4u);
    P32(ui_fs, skse_guest_cstr("InventoryMenu"));
    uint32_t saved_esp = REG(&cpu, R_ESP);
    uint32_t ui_frame = 0x01F00000u - 32u;
    P32(ui_frame + 4u, ui_fs);
    P32(ui_frame + 8u, 1u); /* kMessage_Open */
    SETREG(&cpu, R_ESP, ui_frame);
    skse_hook_ui_message(&cpu);
    SETREG(&cpu, R_ESP, saved_esp);
    assert(g_queued_count == 2);
    assert(strcmp(g_queued[1].name, "OnMenuOpen") == 0);
    assert(strcmp(g_queued[1].strs[0], "InventoryMenu") == 0);

    /* 5. Scaleform _global.skse injection & StoreIndices/LoadIndices round-trip via thunk */
    SETREG(&cpu, 24 /* R_ESI */, MOCK_MOVIE_VA);
    skse_hook_scaleform_load_movie(&cpu);
    assert(g_global_skse_obj_data != 0);
    MockGFxObj *skse_obj = find_gfx_obj(g_global_skse_obj_data);
    assert(skse_obj != NULL);
    int saw_version = 0, saw_store = 0, saw_load = 0, saw_mapped = 0;
    uint32_t store_id = 0, load_id = 0, mapped_id = 0;
    for (int i = 0; i < skse_obj->member_count; i++) {
        if (strcmp(skse_obj->members[i].name, "version") == 0) {
            saw_version = 1;
            MockGFxObj *ver_obj = find_gfx_obj((uint32_t)skse_obj->members[i].num);
            assert(ver_obj != NULL && ver_obj->member_count == 4);
        } else if (strcmp(skse_obj->members[i].name, "StoreIndices") == 0) {
            saw_store = 1;
            store_id = skse_obj->members[i].handler_fn_id;
        } else if (strcmp(skse_obj->members[i].name, "LoadIndices") == 0) {
            saw_load = 1;
            load_id = skse_obj->members[i].handler_fn_id;
        } else if (strcmp(skse_obj->members[i].name, "GetMappedKey") == 0) {
            saw_mapped = 1;
            mapped_id = skse_obj->members[i].handler_fn_id;
        }
    }
    assert(saw_version && saw_store && saw_load && saw_mapped);

    /* StoreIndices / LoadIndices direct & via SKSE_THUNK_GFX_CALL */
    double vals[3] = { 10.0, 20.5, 30.0 };
    skse_store_indices("SKYUI_COL", vals, 3);
    double out_vals[4] = {0};
    int loaded = skse_load_indices("SKYUI_COL", out_vals, 4);
    assert(loaded == 3 && fabs(out_vals[1] - 20.5) < 1e-6);

    /* Exercise SKSE_THUNK_GFX_CALL on LoadIndices (with missing key) */
    uint32_t gfx_params = gmalloc(0x20u);
    uint32_t gfx_args   = gmalloc(32u);
    uint32_t arr_out    = gmalloc(16u);
    P32(gfx_args + 4u, SKSE_GFX_STRING);
    P32(gfx_args + 8u, skse_guest_cstr("NON_EXISTENT"));
    P32(arr_out + 4u, SKSE_GFX_UNDEFINED);
    P32(gfx_args + 16u + 4u, SKSE_GFX_ARRAY);
    P32(gfx_params + 0x04u, MOCK_MOVIE_VA);
    P32(gfx_params + 0x10u, gfx_args);
    P32(gfx_params + 0x14u, 2u);
    P32(gfx_params + 0x18u, load_id);
    skse_call_thiscall(&cpu, SKSE_THUNK_GFX_CALL, 0u, 1, &gfx_params);
    (void)store_id;

    /* 6. GetMappedKey returns valid gamepad & keyboard DX scan codes */
    uint32_t mk_ret = gmalloc(16u);
    P32(gfx_args + 4u, SKSE_GFX_STRING);
    P32(gfx_args + 8u, skse_guest_cstr("Accept"));
    double dev2 = 2.0;
    P32(gfx_args + 16u + 4u, SKSE_GFX_NUMBER);
    memcpy(MEM + gfx_args + 16u + 8u, &dev2, 8);
    P32(gfx_params + 0x00u, mk_ret);
    P32(gfx_params + 0x14u, 2u);
    P32(gfx_params + 0x18u, mapped_id);
    skse_call_thiscall(&cpu, SKSE_THUNK_GFX_CALL, 0u, 1, &gfx_params);
    assert(fabs(skse_gfx_val_number(mk_ret) - 276.0) < 1e-6);
    double dev0 = 0.0;
    memcpy(MEM + gfx_args + 16u + 8u, &dev0, 8);
    skse_call_thiscall(&cpu, SKSE_THUNK_GFX_CALL, 0u, 1, &gfx_params);
    assert(fabs(skse_gfx_val_number(mk_ret) - 28.0) < 1e-6);

    /* 7. UTF-16LE BOM translation file loading into BSScaleformTranslator */
    const char *trans_path = "/tmp/skse_test_trans.txt";
    FILE *tf = fopen(trans_path, "wb");
    assert(tf != NULL);
    const char *sample_txt = "$SU_PAGEMAIN\tMain\r\n$SU_RANDOM\tRandom\r\n";
    uint8_t bom[2] = { 0xFF, 0xFE };
    fwrite(bom, 1, 2, tf);
    for (const char *p = sample_txt; *p; p++) {
        uint8_t pair[2] = { (uint8_t)*p, 0 };
        fwrite(pair, 1, 2, tf);
    }
    fclose(tf);
    int n_trans = skse_load_translation_file_host(&cpu, 0x01830000u, trans_path);
    remove(trans_path);
    assert(n_trans == 2 && g_trans_count == 2);
    assert(strcmp(g_trans[0].key, "$SU_PAGEMAIN") == 0 && strcmp(g_trans[0].val, "Main") == 0);
    assert(strcmp(g_trans[1].key, "$SU_RANDOM") == 0 && strcmp(g_trans[1].val, "Random") == 0);

    /* 8. FormList.ToArray and FormList.AddForms */
    uint32_t src_list = gmalloc(0x30u), dst_list = gmalloc(0x30u);
    uint32_t src_arr_buf = gmalloc(16u * 4u), dst_arr_buf = gmalloc(16u * 4u);
    P32(src_list + 0x14u, src_arr_buf);
    P32(src_list + 0x1Cu, 2u);
    P32(src_arr_buf + 0u, MOCK_PLAYER_FORM_VA);
    P32(src_arr_buf + 4u, MOCK_RING_FORM_VA);
    P32(dst_list + 0x14u, dst_arr_buf);
    P32(dst_list + 0x1Cu, 0u);

    uint32_t src_list_val = make_vm_val_obj_handle(0x2001ULL, src_list);
    uint32_t dst_list_val = make_vm_val_obj_handle(0x2002ULL, dst_list);
    call_papyrus(&cpu, "FormList", "ToArray", src_list_val, 0, NULL, res);
    uint32_t vm_arr = G32(res + 4u);
    assert(vm_arr != 0 && G32(vm_arr + 0x08u) == 2u);
    call_papyrus(&cpu, "FormList", "AddForms", dst_list_val, 1, &res, gmalloc(8u));
    assert(G32(dst_list + 0x1Cu) == 2u);
    assert(G32(dst_arr_buf + 0u) == MOCK_PLAYER_FORM_VA);
    assert(G32(dst_arr_buf + 4u) == MOCK_RING_FORM_VA);

    /* 9. Phase 3 + 4: full SKSE 1.7.3 native surface (789 SKSE-only + a few that
       also exist in vanilla scripts), GameSetting, Form weight/keywords, Keyword,
       Armor, Weapon, Spell, Quest, Cell, LeveledItem */
    assert(skse_papyrus_registered_count() >= 1400u);
    assert(skse_papyrus_registered_count() < 4096u);
    /* Phase 4 spot checks: one class per generated file */
    assert(find_reg_fn("Weapon", "GetCritMultiplier") != NULL);
    assert(find_reg_fn("Perk", "GetNumEntries") != NULL);
    assert(find_reg_fn("CombatStyle", "GetOffensiveMult") != NULL);
    /* Enchantment has no GetMagicEffects/GetEffect*s in SKSE 1.7.3 and LeveledActor
       has no ChanceNone accessors; registering them breaks the script link. */
    assert(find_reg_fn("Enchantment", "GetMagicEffects") == NULL);
    assert(find_reg_fn("LeveledActor", "GetChanceNone") == NULL);
    assert(find_reg_fn("LeveledSpell", "GetNthCount") == NULL);
    assert(find_reg_fn("Quest", "GetName") == NULL);
    assert(find_reg_fn("Race", "IsPlayable") == NULL);
    assert(find_reg_fn("Actor", "GetWornFormId") == NULL);
    assert(find_reg_fn("Actor", "GetWornItemId") != NULL);
    assert(find_reg_fn("Game", "GetPlayerMovementMode") != NULL);

    /* Mock GameSettingCollection NiTMap */
    uint32_t gsc = gmalloc(0x130u), bkts = gmalloc(4u * 4u), gnode = gmalloc(12u), gset = gmalloc(12u);
    P32(TESV_GAMESETTINGCOLL_PTR, gsc);
    P32(gsc + 0x110u, 4u);
    P32(gsc + 0x114u, bkts);
    P32(bkts + 4u, gnode);
    float gmst_v = 0.12f;
    uint32_t gmst_bits = 0; memcpy(&gmst_bits, &gmst_v, 4);
    P32(gset + 4u, gmst_bits);
    P32(gnode + 4u, skse_guest_cstr("fArmorScalingFactor"));
    P32(gnode + 8u, gset);
    uint32_t g_name = make_vm_val_str("fArmorScalingFactor");
    call_papyrus(&cpu, "Game", "GetGameSettingFloat", 0, 1, &g_name, res);
    float got_g = 0.0f; memcpy(&got_g, MEM + res + 4, 4);
    assert(G32(res) == SKSE_VM_FLOAT && fabsf(got_g - 0.12f) < 1e-4f);
    float new_gmst = 0.15f; uint32_t ng_bits = 0; memcpy(&ng_bits, &new_gmst, 4);
    uint32_t gset_val = gmalloc(8u); P32(gset_val, SKSE_VM_FLOAT); P32(gset_val + 4, ng_bits);
    uint32_t gset_args[2] = { g_name, gset_val };
    call_papyrus(&cpu, "Game", "SetGameSettingFloat", 0, 2, gset_args, gmalloc(8u));
    call_papyrus(&cpu, "Game", "GetGameSettingFloat", 0, 1, &g_name, res);
    memcpy(&got_g, MEM + res + 4, 4);
    assert(fabsf(got_g - 0.15f) < 1e-4f);

    /* Mock TESDataHandler Keyword array (formType 0x04) & Form.GetKeywords / Weight */
    uint32_t dh = gmalloc(0x700u), kw_arr = gmalloc(8u), kw1 = gmalloc(0x20u);
    P32(TESV_DATAHANDLER_PTR, dh);
    MEM[kw1 + 0x12u] = 0x04u;
    P32(kw1 + 0x14u, skse_guest_cstr("ArmorHeavy"));
    P32(kw_arr, kw1);
    P32(dh + 0x08u + 0x04u * 12u + 0u, kw_arr);
    P32(dh + 0x08u + 0x04u * 12u + 8u, 1u);
    uint32_t kw_name = make_vm_val_str("ArmorHeavy");
    call_papyrus(&cpu, "Keyword", "GetKeyword", 0, 1, &kw_name, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == kw1);
    uint32_t kw_val = make_vm_val_obj_handle(0x3001ULL, kw1);
    call_papyrus(&cpu, "Keyword", "GetString", kw_val, 0, NULL, res);
    assert(strcmp(GSTR(G32(res + 4)), "ArmorHeavy") == 0);

    /* TESRace: the DATA block is at +0x80, so the playable flag is +0xA0 bit 0; the
       skin is +0x34 and the default voice types +0x18C male / +0x190 female. This code
       used +0x38 for the flags, which is the BGSBipedObjectForm vtable pointer inside
       TESRace - always even, so no race was ever reported playable. */
    uint32_t race_arr = gmalloc(8u), race1 = gmalloc(0x200u), race2 = gmalloc(0x200u);
    uint32_t r_skin = gmalloc(0x20u), r_voice = gmalloc(0x20u);
    MEM[race1 + 0x12u] = 0x0Eu; MEM[race2 + 0x12u] = 0x0Eu;
    MEM[r_skin + 0x12u] = 0x1Au;    /* kArmor */
    MEM[r_voice + 0x12u] = 0x62u;   /* kVoiceType */
    P32(race1 + 0xA0u, 1u);         /* playable */
    P32(race2 + 0xA0u, 0u);
    P32(race1 + 0x38u, 0x010A62B4u);/* vtable pointer the old code mistook for flags */
    P32(race1 + 0x34u, r_skin);
    P32(race1 + 0x18Cu, r_voice);
    P32(race1 + 0x1D0u, skse_guest_cstr("NordRace")); /* TESRace::GetEditorID (0x57A950) */
    P32(race2 + 0x1B8u, skse_guest_cstr("NordRace")); /* wrong offset must NOT match */
    P32(race_arr + 0u, race1); P32(race_arr + 4u, race2);
    P32(dh + 0x08u + 0x0Eu * 12u + 0u, race_arr);
    P32(dh + 0x08u + 0x0Eu * 12u + 8u, 2u);
    call_papyrus(&cpu, "Race", "GetRace", 0, 1, (uint32_t[1]){ make_vm_val_str("NordRace") }, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == race1);
    call_papyrus(&cpu, "Race", "GetNumPlayableRaces", 0, 0, NULL, res);
    assert(G32(res + 4) == 1u);
    uint32_t zero_idx = make_vm_val_int(0);
    call_papyrus(&cpu, "Race", "GetNthPlayableRace", 0, 1, &zero_idx, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == race1);
    uint32_t race1_v = make_vm_val_obj_handle(0x300BULL, race1);
    call_papyrus(&cpu, "Race", "GetSkin", race1_v, 0, NULL, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == r_skin);
    uint32_t female_f = make_vm_val_int(0);
    call_papyrus(&cpu, "Race", "GetDefaultVoiceType", race1_v, 1, &female_f, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == r_voice);

    /* TESNPC: skin +0x9C, combat style +0x118, outfits +0x13C default / +0x140 sleep.
       +0x138 is the far skin, which the old code returned as the default outfit. */
    uint32_t npc = gmalloc(0x200u), n_skin = gmalloc(0x20u), n_cs = gmalloc(0x20u);
    uint32_t n_out = gmalloc(0x20u), n_sleep = gmalloc(0x20u), n_far = gmalloc(0x20u);
    MEM[npc + 0x12u] = 0x2Bu;
    MEM[n_skin + 0x12u] = 0x1Au;  MEM[n_cs + 0x12u] = 0x50u;
    MEM[n_out + 0x12u] = 0x7Cu;   MEM[n_sleep + 0x12u] = 0x7Cu;
    MEM[n_far + 0x12u] = 0x1Au;   /* far skin: an Armor, not an Outfit */
    P32(npc + 0x9Cu, n_skin);
    P32(npc + 0x118u, n_cs);
    P32(npc + 0x138u, n_far);
    P32(npc + 0x13Cu, n_out);
    P32(npc + 0x140u, n_sleep);
    uint32_t npc_v = make_vm_val_obj_handle(0x300CULL, npc);
    call_papyrus(&cpu, "ActorBase", "GetSkin", npc_v, 0, NULL, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == n_skin);
    call_papyrus(&cpu, "ActorBase", "GetCombatStyle", npc_v, 0, NULL, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == n_cs);
    uint32_t sleep_f = make_vm_val_int(0);
    call_papyrus(&cpu, "ActorBase", "GetOutfit", npc_v, 1, &sleep_f, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == n_out);
    uint32_t sleep_t = make_vm_val_int(1);
    call_papyrus(&cpu, "ActorBase", "GetOutfit", npc_v, 1, &sleep_t, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == n_sleep);
    /* a wrongly typed slot reads as None instead of leaking the wrong object */
    P32(npc + 0x13Cu, n_far);
    call_papyrus(&cpu, "ActorBase", "GetOutfit", npc_v, 1, &sleep_f, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == 0u);
    P32(npc + 0x13Cu, n_out);

    uint32_t ring_kwf = MOCK_RING_FORM_VA + 0x240u;
    P32(ring_kwf + 4u, kw_arr);
    P32(ring_kwf + 8u, 1u);
    call_papyrus(&cpu, "Form", "GetNumKeywords", ring_self, 0, NULL, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 1u);
    call_papyrus(&cpu, "Form", "GetKeywords", ring_self, 0, NULL, res);
    assert(G32(G32(res + 4) + 0x08u) == 1u);

    uint32_t new_w = gmalloc(8u);
    float wval = 4.5f; uint32_t wbits = 0; memcpy(&wbits, &wval, 4);
    P32(new_w, SKSE_VM_FLOAT); P32(new_w + 4, wbits);
    call_papyrus(&cpu, "Form", "SetWeight", ring_self, 1, &new_w, gmalloc(8u));
    call_papyrus(&cpu, "Form", "GetWeight", ring_self, 0, NULL, res);
    float got_w = 0.0f; memcpy(&got_w, MEM + res + 4, 4);
    assert(fabsf(got_w - 4.5f) < 1e-4f);

    /* Armor, Weapon, Spell, Quest, Cell, LeveledItem */
    uint32_t arm = gmalloc(0x300u);
    P32(arm + 0x110u, 3500u);
    uint32_t arm_v = make_vm_val_obj_handle(0x3002ULL, arm);
    call_papyrus(&cpu, "Armor", "GetArmorRating", arm_v, 0, NULL, res);
    assert(G32(res) == SKSE_VM_INT && G32(res + 4) == 35u);

    uint32_t weap = gmalloc(0x300u);
    uint32_t weap_ad = weap + 0x200u;
    P32(weap_ad + 4u, 22u);
    MEM[weap + 0xF1u] = 1u; /* Sword */
    /* DNAM begins at weapon+0xC0, so speed is +0xC4 and reach +0xC8. */
    float spd = 1.25f; uint32_t sbits = 0; memcpy(&sbits, &spd, 4); P32(weap + 0xC4u, sbits);
    float rch = 0.7f;  uint32_t rbits = 0; memcpy(&rbits, &rch, 4); P32(weap + 0xC8u, rbits);
    P32(weap + 0xFCu, 9u);              /* CRDT crit damage u16 at +0xFC */
    P32(weap + 0xF8u, 0xDEADBEEFu);     /* CRDT crit effect SpellItem*, must survive */
    uint32_t weap_v = make_vm_val_obj_handle(0x3003ULL, weap);
    call_papyrus(&cpu, "Weapon", "GetBaseDamage", weap_v, 0, NULL, res);
    assert(G32(res + 4) == 22u);
    call_papyrus(&cpu, "Weapon", "GetWeaponType", weap_v, 0, NULL, res);
    assert(G32(res + 4) == 1u);
    call_papyrus(&cpu, "Weapon", "GetSpeed", weap_v, 0, NULL, res);
    float got_s = 0.0f; memcpy(&got_s, MEM + res + 4, 4);
    assert(fabsf(got_s - 1.25f) < 1e-4f);
    call_papyrus(&cpu, "Weapon", "GetReach", weap_v, 0, NULL, res);
    float got_r = 0.0f; memcpy(&got_r, MEM + res + 4, 4);
    assert(fabsf(got_r - 0.7f) < 1e-4f);
    /* Crit damage is the UInt16 at +0xFC. Writing it must leave the crit effect
       pointer at +0xF8 alone - this code used to write the damage over that pointer,
       which the engine dereferences on a critical hit. */
    call_papyrus(&cpu, "Weapon", "GetCritDamage", weap_v, 0, NULL, res);
    assert(G32(res + 4) == 9u);
    uint32_t crit_v = make_vm_val_int(13);
    call_papyrus(&cpu, "Weapon", "SetCritDamage", weap_v, 1, &crit_v, gmalloc(8u));
    assert((G32(weap + 0xFCu) & 0xFFFFu) == 13u);
    assert(G32(weap + 0xF8u) == 0xDEADBEEFu);

    /* The slot mask and armor type live in BGSBipedObjectForm, not in the MODEL block
       that TESBipedModelForm points at. The mock RTTI cast puts every subobject at
       +0x200, so a write landing there and leaving +0x204/+0x208 of the model block
       alone is what distinguishes the two. */
    uint32_t arm_biped = arm + 0x200u;
    P32(arm_biped + 0x04u, 0x4u);       /* slot 32 */
    P32(arm_biped + 0x08u, 1u);         /* light armor */
    call_papyrus(&cpu, "Armor", "GetSlotMask", arm_v, 0, NULL, res);
    assert(G32(res + 4) == 0x4u);
    call_papyrus(&cpu, "Armor", "GetWeightClass", arm_v, 0, NULL, res);
    assert(G32(res + 4) == 1u);
    uint32_t slot_v = make_vm_val_int(0x8);
    call_papyrus(&cpu, "Armor", "AddSlotToMask", arm_v, 1, &slot_v, res);
    assert(G32(res + 4) == 0xCu && G32(arm_biped + 0x04u) == 0xCu);
    call_papyrus(&cpu, "Armor", "RemoveSlotFromMask", arm_v, 1, &slot_v, res);
    assert(G32(res + 4) == 0x4u && G32(arm_biped + 0x04u) == 0x4u);

    /* TESEnchantableForm is { +0x00 vtable, +0x04 EnchantmentItem*, +0x08 ?,
       +0x0A UInt16 maxCharge }, verified against TESV.exe 1.9.32.0.8: the subobject
       sits at +0x30 in TESObjectARMO and +0x4C in TESObjectWEAP, and their loaders
       store EITM to form+0x34 and form+0x50 respectively. Writing the pointer to
       +0x08, as this code used to, destroyed both the field at +0x08 and maxCharge. */
    uint32_t armo = gmalloc(0x300u), esub = armo + 0x200u;
    uint32_t ench_a = gmalloc(0x20u), ench_b = gmalloc(0x20u), not_ench = gmalloc(0x20u);
    MEM[ench_a + 0x12u] = 0x15u;    /* kEnchantment */
    MEM[ench_b + 0x12u] = 0x15u;
    MEM[not_ench + 0x12u] = 0x1Au;  /* kArmor */
    P32(esub + 0x04u, ench_a);
    P32(esub + 0x08u, 0xA5A5A5A5u); /* sentinel across +0x08 and maxCharge */
    uint32_t armo_v = make_vm_val_obj_handle(0x3007ULL, armo);
    call_papyrus(&cpu, "Armor", "GetEnchantment", armo_v, 0, NULL, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == ench_a);
    uint32_t ench_b_v = make_vm_val_obj_handle(0x3008ULL, ench_b);
    call_papyrus(&cpu, "Armor", "SetEnchantment", armo_v, 1, &ench_b_v, res);
    assert(G32(esub + 0x04u) == ench_b);
    assert(G32(esub + 0x08u) == 0xA5A5A5A5u);
    /* a form that is not an Enchantment is refused */
    uint32_t not_ench_v = make_vm_val_obj_handle(0x3009ULL, not_ench);
    call_papyrus(&cpu, "Armor", "SetEnchantment", armo_v, 1, &not_ench_v, res);
    assert(G32(esub + 0x04u) == ench_b);
    /* an empty slot reads as None rather than as a bogus form */
    P32(esub + 0x04u, 0u);
    call_papyrus(&cpu, "Armor", "GetEnchantment", armo_v, 0, NULL, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == 0u);

    /* MagicEffect.GetAssociatedSkill resolves the actor value at properties+0x0C
       (form+0x44) through the engine's own ActorValueList names, so it agrees with
       SetAssociatedSkill for every skill and not just the six magic schools. */
    assert(strcmp(skse_av_name(20), "Destruction") == 0);
    assert(strcmp(skse_av_name(6), "OneHanded") == 0);
    assert(skse_av_name(-1)[0] == '\0' && skse_av_name(9999)[0] == '\0');
    assert(skse_av_id("destruction") == 20 && skse_av_id("OneHanded") == 6);
    assert(skse_av_id("None") == -1 && skse_av_id("") == -1 && skse_av_id(NULL) == -1);
    uint32_t mgef = gmalloc(0x80u);
    uint32_t mgef_v = make_vm_val_obj_handle(0x300AULL, mgef);
    P32(mgef + 0x44u, 6u);       /* OneHanded: unreachable before the table was shared */
    call_papyrus(&cpu, "MagicEffect", "GetAssociatedSkill", mgef_v, 0, NULL, res);
    assert(strcmp(GSTR(G32(res + 4)), "OneHanded") == 0);
    P32(mgef + 0x44u, 0xFFFFFFFFu);
    call_papyrus(&cpu, "MagicEffect", "GetAssociatedSkill", mgef_v, 0, NULL, res);
    assert(GSTR(G32(res + 4))[0] == '\0');

    uint32_t spl = gmalloc(0x300u), mi = spl + 0x200u, effs = gmalloc(8u), eff0 = gmalloc(0x20u), eff1 = gmalloc(0x20u);
    MEM[spl + 0x12u] = 0x16u; /* kSpell */
    float mag0 = 15.0f, mag1 = 40.0f;
    memcpy(MEM + eff0, &mag0, 4); memcpy(MEM + eff1, &mag1, 4);
    P32(effs + 0, eff0); P32(effs + 4, eff1);
    P32(mi + 0x34u, effs); P32(mi + 0x3Cu, 2u);
    uint32_t spl_v = make_vm_val_obj_handle(0x3004ULL, spl);
    call_papyrus(&cpu, "Spell", "GetNumEffects", spl_v, 0, NULL, res);
    assert(G32(res + 4) == 2u);
    call_papyrus(&cpu, "Spell", "GetCostliestEffectIndex", spl_v, 0, NULL, res);
    assert(G32(res + 4) == 1u);

    uint32_t qst = gmalloc(0x100u), al_arr = gmalloc(4u), al0 = gmalloc(0x20u);
    MEM[qst + 0x12u] = 0x4Du; /* kQuest */
    MEM[qst + 0x82u] = 50u;   /* TESQuest::Load DNAM priority (0x56DD92) */
    P32(al0 + 4u, skse_guest_cstr("PlayerAlias"));
    P32(al_arr, al0); P32(qst + 0x30u, al_arr); P32(qst + 0x38u, 1u);
    uint32_t qst_v = make_vm_val_obj_handle(0x3005ULL, qst);
    call_papyrus(&cpu, "Quest", "GetNumAliases", qst_v, 0, NULL, res);
    assert(G32(res + 4) == 1u);
    call_papyrus(&cpu, "Quest", "GetPriority", qst_v, 0, NULL, res);
    assert(G32(res + 4) == 50u);
    /* A BGSBaseAlias is not a TESForm, so it goes through the engine's own alias
       packer (TESV_VMPACK_ALIAS) rather than skse_pack_form, which would build a
       handle through the form handle policy and resolve to nothing or to an
       unrelated form. A miss still yields None. */
    uint32_t pf_before = g_pack_form_count, pa_before = g_pack_alias_count;
    uint32_t al_nm = make_vm_val_str("PlayerAlias");
    call_papyrus(&cpu, "Quest", "GetAliasByName", qst_v, 1, &al_nm, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == al0);
    assert(g_pack_alias_count == pa_before + 1u && g_pack_form_count == pf_before);
    call_papyrus(&cpu, "Quest", "GetAliases", qst_v, 0, NULL, res);
    uint32_t q_al_arr = G32(res + 4u);
    assert(q_al_arr && G32(q_al_arr + 0x08u) == 1u);
    uint32_t al_miss = make_vm_val_str("NoSuchAlias");
    call_papyrus(&cpu, "Quest", "GetAliasByName", qst_v, 1, &al_miss, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == 0u);

    /* Phase 4 audit fixes & newly pinned implementations */
    /* 1. UICallback > 8 args dynamic storage (20 ints) */
    call_papyrus(&cpu, "UICallback", "Create", 0, 2,
                 (uint32_t[2]){ make_vm_val_str("HUD Menu"), make_vm_val_str("_root.cb") }, res);
    int32_t cb_h = (int32_t)G32(res + 4u);
    assert(cb_h > 0);
    uint32_t big_iarr_ptr = gmalloc(0x14u + 20u * 8u);
    P32(big_iarr_ptr + 0x08u, 20u);
    for (uint32_t i = 0; i < 20u; i++) {
        P32(big_iarr_ptr + 0x14u + i * 8u, SKSE_VM_INT);
        P32(big_iarr_ptr + 0x14u + i * 8u + 4u, i + 100u);
    }
    uint32_t big_iarr_v = gmalloc(8u);
    P32(big_iarr_v, SKSE_VM_INT_ARR); P32(big_iarr_v + 4u, big_iarr_ptr);
    call_papyrus(&cpu, "UICallback", "PushIntA", 0, 2,
                 (uint32_t[2]){ make_vm_val_int(cb_h), big_iarr_v }, res);
    call_papyrus(&cpu, "UICallback", "Release", 0, 1, (uint32_t[1]){ make_vm_val_int(cb_h) }, res);

    /* 2. ColorForm / Weather / Book.GetSkill(16,17) / SoundDescriptor / Weapon Skill+Resist / Spell MagickaCost / TempClone */
    uint32_t cf = gmalloc(0x40u);
    MEM[cf + 0x12u] = 0x85u;
    MEM[cf + 0x1Cu] = 0x11u; MEM[cf + 0x1Du] = 0x22u; MEM[cf + 0x1Eu] = 0x33u; MEM[cf + 0x1Fu] = 0u;
    uint32_t cf_v = make_vm_val_obj_handle(0x4001ULL, cf);
    call_papyrus(&cpu, "ColorForm", "GetColor", cf_v, 0, NULL, res);
    assert(G32(res + 4u) == 0x00112233u);
    uint32_t cf_new = make_vm_val_int(0x00445566);
    call_papyrus(&cpu, "ColorForm", "SetColor", cf_v, 1, &cf_new, res);
    assert(MEM[cf + 0x1Cu] == 0x44u && MEM[cf + 0x1Du] == 0x55u && MEM[cf + 0x1Eu] == 0x66u);

    uint32_t wth = gmalloc(0x600u);
    MEM[wth + 0x12u] = 0x36u;
    MEM[wth + 0x55Cu] = 128u;
    MEM[wth + 0x55Du] = 255u;
    uint32_t wth_v = make_vm_val_obj_handle(0x4002ULL, wth);
    call_papyrus(&cpu, "Weather", "GetSunGlare", wth_v, 0, NULL, res);
    float f_out = 0.0f; memcpy(&f_out, MEM + res + 4u, 4);
    assert(fabsf(f_out - (128.0f / 255.0f)) < 0.002f);
    call_papyrus(&cpu, "Weather", "GetSunDamage", wth_v, 0, NULL, res);
    memcpy(&f_out, MEM + res + 4u, 4);
    assert(fabsf(f_out - 1.0f) < 0.002f);

    uint32_t bk = gmalloc(0xB0u), bk_vt = gmalloc(0x30u);
    P32(bk + 0x00u, bk_vt);
    P32(bk_vt + 0x24u, 0x00451980u);
    MEM[bk + 0x12u] = 0x1Bu;
    MEM[bk + 0x94u] = 0x01u;
    P32(bk + 0x98u, 17u); /* Speechcraft (23 >= 17) */
    uint32_t bk_v = make_vm_val_obj_handle(0x4003ULL, bk);
    call_papyrus(&cpu, "Book", "GetSkill", bk_v, 0, NULL, res);
    assert(G32(res + 4u) == 17u);

    uint32_t sd = gmalloc(0x40u), sd_sub = gmalloc(0x30u);
    MEM[sd + 0x12u] = 0x80u; P32(sd + 0x18u, sd_sub);
    P32(sd_sub + 0x00u, 0x0108E46Cu); /* BGSStandardSoundDef vtbl */
    MEM[sd_sub + 0x1Du] = 42u;
    uint32_t sd_v = make_vm_val_obj_handle(0x4004ULL, sd);
    call_papyrus(&cpu, "SoundDescriptor", "GetFrequencyVariance", sd_v, 0, NULL, res);
    assert(G32(res + 4u) == 42u);
    uint32_t fv_arg = make_vm_val_int(99);
    call_papyrus(&cpu, "SoundDescriptor", "SetFrequencyVariance", sd_v, 1, &fv_arg, res);
    assert(MEM[sd_sub + 0x1Du] == 99u);

    uint32_t wp = gmalloc(0x140u);
    MEM[wp + 0x12u] = 0x29u;
    P32(wp + 0xE4u, 0xFFFFFFFFu); P32(wp + 0xE8u, 0xFFFFFFFFu);
    uint32_t wp_v = make_vm_val_obj_handle(0x4005ULL, wp);
    uint32_t s_onehanded = make_vm_val_str("OneHanded"), s_none = make_vm_val_str("None");
    call_papyrus(&cpu, "Weapon", "SetSkill", wp_v, 1, &s_onehanded, res);
    assert(G32(wp + 0xE4u) == 6u);
    call_papyrus(&cpu, "Weapon", "SetSkill", wp_v, 1, &s_none, res);
    assert(G32(wp + 0xE4u) == 0xFFFFFFFFu);

    call_papyrus(&cpu, "Spell", "GetMagickaCost", spl_v, 0, NULL, res);
    assert(G32(res + 4u) == 42u);

    call_papyrus(&cpu, "Form", "TempClone", bk_v, 0, NULL, res);
    uint32_t bk_clone = skse_unpack_form(&cpu, res, MOCK_REG_VA);
    assert(bk_clone != 0u && bk_clone != bk && MEM[bk_clone + 0x12u] == 0x1Bu);

    /* 3. NiNodeUpdate event + Actor.QueueNiNodeUpdate */
    uint32_t q_before = (uint32_t)g_queued_count;
    call_papyrus(&cpu, "Form", "RegisterForNiNodeUpdate", cf_v, 0, NULL, res);
    call_papyrus(&cpu, "Actor", "QueueNiNodeUpdate", make_vm_val_obj_handle(0x14ULL, MOCK_PLAYER_FORM_VA), 0, NULL, res);
    assert((uint32_t)g_queued_count == q_before + 1u);
    assert(strcmp(g_queued[q_before].name, "OnNiNodeUpdate") == 0);
    assert(g_queued[q_before].types[0] == MOCK_TYPED_TI_BASE + 0x3Du * 8u);
    call_papyrus(&cpu, "Form", "UnregisterForNiNodeUpdate", cf_v, 0, NULL, res);

    /* 4. ActorValueInfo.GetPerks */
    uint32_t avi = gmalloc(0xD0u), tree_root = gmalloc(0x40u), tree_ch = gmalloc(0x40u);
    uint32_t perk1 = gmalloc(0x60u), perk2 = gmalloc(0x60u), tree_ch_arr = gmalloc(4u);
    MEM[avi + 0x12u] = 0x5Fu; /* kActorValueInfo */
    MEM[perk1 + 0x12u] = 0x5Cu; P32(perk1 + 0x08u, 0x1111u);
    MEM[perk2 + 0x12u] = 0x5Cu;
    P32(perk1 + 0x48u, perk2);
    P32(tree_root + 0x20u, perk1);
    P32(tree_ch_arr, tree_ch);
    P32(tree_root + 0x08u, tree_ch_arr); P32(tree_root + 0x10u, 1u);
    P32(avi + 0xBCu, tree_root);
    uint32_t avi_v = make_vm_val_obj_handle(0x4006ULL, avi);
    uint32_t act_v = make_vm_val_obj_handle(0x14ULL, MOCK_PLAYER_FORM_VA);
    call_papyrus(&cpu, "ActorValueInfo", "GetPerks", avi_v, 3,
                 (uint32_t[3]){ act_v, make_vm_val_bool(0), make_vm_val_bool(1) }, res);
    uint32_t perk_arr = G32(res + 4u);
    assert(perk_arr && G32(perk_arr + 0x08u) == 1u); /* owned-only sees perk1, not unowned perk2 */

    /* 5. ref_from_handle atomic drop + BSHandleRefObject DeleteThis */
    uint32_t tref = gmalloc(0x60u), tref_vt = gmalloc(0x20u);
    MEM[tref + 0x12u] = 0x3Du;
    P32(tref + 0x14u, tref_vt);
    P32(tref_vt + 4u, MOCK_DELETE_THIS_VA);
    P32(tref + 0x18u, 1u);
    g_mock_handle_target_va = tref;
    P32(0x01B3E6ECu, 0x00100001u);
    uint32_t dt_before = g_mock_deletethis_count;
    call_papyrus(&cpu, "Game", "GetCurrentConsoleRef", 0, 0, NULL, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == tref && g_mock_deletethis_count == dt_before);
    assert(G32(tref + 0x18u) == 1u);
    P32(tref + 0x18u, 0u); /* Lookup bumps 0->1, drop brings 1->0 => DeleteThis + None */
    call_papyrus(&cpu, "Game", "GetCurrentConsoleRef", 0, 0, NULL, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == 0u && g_mock_deletethis_count == dt_before + 1u);

    /* 6. ObjectReference.SetDisplayName + ExtraData + Perk.SetNthEntryStage + DefaultObjectManager */
    P32(0x01245C60u + 8u, 0x444C4F47u); /* 'GOLD' */
    uint32_t dom_v = make_vm_val_obj_handle(0x4007ULL, gmalloc(0x20u));
    call_papyrus(&cpu, "DefaultObjectManager", "SetForm", dom_v, 2,
                 (uint32_t[2]){ make_vm_val_str("GOLD"), make_vm_val_obj_handle(0x12345ULL, MOCK_RING_FORM_VA) }, res);
    call_papyrus(&cpu, "DefaultObjectManager", "GetForm", dom_v, 1, (uint32_t[1]){ make_vm_val_str("gold") }, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == MOCK_RING_FORM_VA);

    uint32_t pk_stage = gmalloc(0x50u), pk_ent_arr = gmalloc(4u), pk_ent = gmalloc(0x20u);
    MEM[pk_stage + 0x12u] = 0x5Cu;
    P32(pk_ent + 0x00u, 0x010A368Cu); /* QuestPerkEntry */
    P32(pk_ent + 0x0Cu, 0xBEEF0001u); /* +0x0E..+0x0F = 0xBEEF sentinel */
    P32(pk_ent_arr, pk_ent); P32(pk_stage + 0x3Cu, pk_ent_arr); P32(pk_stage + 0x44u, 1u);
    call_papyrus(&cpu, "Perk", "SetNthEntryStage", make_vm_val_obj_handle(0x4008ULL, pk_stage), 2,
                 (uint32_t[2]){ make_vm_val_int(0), make_vm_val_int(42) }, res);
    assert(G32(res + 4u) == 1u && G32(pk_ent + 0x0Cu) == 0xBEEF002Au);

    uint32_t tref_v = make_vm_val_obj_handle(0x4009ULL, tref);
    call_papyrus(&cpu, "ObjectReference", "SetDisplayName", tref_v, 2,
                 (uint32_t[2]){ make_vm_val_str("Custom Chest"), make_vm_val_bool(1) }, res);
    assert(G32(res + 4u) == 1u && G32(tref + 0x48u) != 0u);
    uint32_t td = G32(tref + 0x48u);
    assert(strcmp(GSTR(G32(td + 0x08u)), "Custom Chest") == 0);

    /* 7. NetImmerse "" root + SetNodeLocalPositionX + SetNodeLocalRotationEuler + Update */
    uint32_t root_ni = gmalloc(0xB8u), ni_vt = gmalloc(0xB0u), actor_vt = gmalloc(0x1C8u);
    P32(root_ni + 0x00u, ni_vt); P32(ni_vt + 0xA4u, MOCK_NI_UPDATE_VA);
    P32(MOCK_PLAYER_FORM_VA + 0x00u, actor_vt);
    P32(actor_vt + 0x1BCu, MOCK_GET_NI_ROOT_VA);
    g_mock_ni_root_va = root_ni;
    uint32_t actor_ni_v = make_vm_val_obj_handle(0x14ULL, MOCK_PLAYER_FORM_VA);
    uint32_t ni_up_before = g_mock_ni_update_count;
    call_papyrus(&cpu, "NetImmerse", "SetNodeLocalPositionX", 0, 4,
                 (uint32_t[4]){ actor_ni_v, make_vm_val_str(""), make_vm_val_float(7.5f), make_vm_val_bool(0) }, res);
    float nx = 0.0f; memcpy(&nx, MEM + root_ni + 0x20u + 0x24u, 4);
    assert(fabsf(nx - 7.5f) < 0.001f && g_mock_ni_update_count == ni_up_before + 1u);
    uint32_t rot_arr = gmalloc(0x14u + 3u * 8u);
    P32(rot_arr + 0x08u, 3u);
    P32(rot_arr + 0x14u + 0u, SKSE_VM_FLOAT); P32(rot_arr + 0x14u + 4u, 0u);
    P32(rot_arr + 0x14u + 8u, SKSE_VM_FLOAT); P32(rot_arr + 0x14u + 12u, 0u);
    P32(rot_arr + 0x14u + 16u, SKSE_VM_FLOAT);
    { float rz = 90.0f; uint32_t b = 0u; memcpy(&b, &rz, 4); P32(rot_arr + 0x14u + 20u, b); }
    uint32_t rot_v = gmalloc(8u);
    P32(rot_v, SKSE_VM_FLOAT_ARR); P32(rot_v + 4u, rot_arr);
    call_papyrus(&cpu, "NetImmerse", "SetNodeLocalRotationEuler", 0, 4,
                 (uint32_t[4]){ actor_ni_v, make_vm_val_str(""), rot_v, make_vm_val_bool(0) }, res);
    assert(G32(res + 4u) == 1u && g_mock_ni_update_count == ni_up_before + 2u);
    float m00 = 0.0f, m01 = 0.0f;
    memcpy(&m00, MEM + root_ni + 0x20u + 0u, 4);
    memcpy(&m01, MEM + root_ni + 0x20u + 4u, 4);
    assert(fabsf(m00) < 0.01f && fabsf(fabsf(m01) - 1.0f) < 0.01f);

    uint32_t ll_f = gmalloc(0x300u), ll = ll_f + 0x200u, ll_e = gmalloc(12u);
    P32(ll_e + 0u, MOCK_RING_FORM_VA);
    P32(ll_e + 4u, (10u << 16) | 3u); /* lvl=10, count=3 */
    P32(ll + 4u, ll_e); MEM[ll + 8u] = 25u; MEM[ll + 10u] = 1u;
    uint32_t ll_v = make_vm_val_obj_handle(0x3006ULL, ll_f);
    call_papyrus(&cpu, "LeveledItem", "GetNumForms", ll_v, 0, NULL, res);
    assert(G32(res + 4) == 1u);
    uint32_t z_idx = make_vm_val_int(0);
    call_papyrus(&cpu, "LeveledItem", "GetNthForm", ll_v, 1, &z_idx, res);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == MOCK_RING_FORM_VA);
    call_papyrus(&cpu, "LeveledItem", "GetNthLevel", ll_v, 1, &z_idx, res);
    assert(G32(res + 4) == 10u);

    /* 8. Typed Form packing + Utility.Resize*Array fill + Input virtual keys */
    P32(pk_stage + 0x48u, pk_stage);
    call_papyrus(&cpu, "Perk", "GetNextPerk", make_vm_val_obj_handle(0x4008ULL, pk_stage), 0, NULL, res);
    assert(G32(res + 0u) == MOCK_TYPED_TI_BASE + 0x5Cu * 8u);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == pk_stage);

    uint32_t src_iarr = gmalloc(0x14u + 2u * 8u);
    P32(src_iarr + 0x08u, 2u);
    P32(src_iarr + 0x14u + 0u, SKSE_VM_INT); P32(src_iarr + 0x14u + 4u, 11u);
    P32(src_iarr + 0x14u + 8u, SKSE_VM_INT); P32(src_iarr + 0x14u + 12u, 22u);
    uint32_t iarr_v = gmalloc(8u);
    P32(iarr_v, SKSE_VM_INT_ARR); P32(iarr_v + 4u, src_iarr);
    call_papyrus(&cpu, "Utility", "ResizeIntArray", 0, 3,
                 (uint32_t[3]){ iarr_v, make_vm_val_int(4), make_vm_val_int(88) }, res);
    uint32_t out_iarr = G32(res + 4u);
    assert(out_iarr && G32(out_iarr + 0x08u) == 4u);
    assert(G32(out_iarr + 0x14u + 4u) == 11u && G32(out_iarr + 0x14u + 28u) == 88u);

    call_papyrus(&cpu, "Input", "GetMappedKey", 0, 2, (uint32_t[2]){ make_vm_val_str("Jump"), make_vm_val_int(-1) }, res);
    assert(G32(res + 4u) == 57u);
    call_papyrus(&cpu, "Input", "GetMappedControl", 0, 1, (uint32_t[1]){ make_vm_val_int(57) }, res);
    assert(G32(res) == SKSE_VM_STRING && strcmp(GSTR(G32(res + 4u)), "Jump") == 0);
    call_papyrus(&cpu, "Input", "HoldKey", 0, 1, (uint32_t[1]){ make_vm_val_int(200) }, res);
    call_papyrus(&cpu, "Input", "IsKeyPressed", 0, 1, (uint32_t[1]){ make_vm_val_int(200) }, res);
    assert(G32(res + 4u) == 1u);
    call_papyrus(&cpu, "Input", "GetNthKeyPressed", 0, 1, (uint32_t[1]){ make_vm_val_int(0) }, res);
    assert((int32_t)G32(res + 4u) == 200);
    call_papyrus(&cpu, "Input", "GetNthKeyPressed", 0, 1, (uint32_t[1]){ make_vm_val_int(999) }, res);
    assert((int32_t)G32(res + 4u) == -1);
    call_papyrus(&cpu, "Input", "ReleaseKey", 0, 1, (uint32_t[1]){ make_vm_val_int(200) }, res);
    call_papyrus(&cpu, "Input", "IsKeyPressed", 0, 1, (uint32_t[1]){ make_vm_val_int(200) }, res);
    assert(G32(res + 4u) == 0u);

    /* 9. Player XP (PlayerCharacter+0x614 -> data+0x00) + deferred SaveGame */
    uint32_t p_skills = gmalloc(0x10u), p_skills_data = gmalloc(0x10u);
    P32(MOCK_PLAYER_FORM_VA + 0x614u, p_skills);
    P32(p_skills + 0x00u, p_skills_data);
    P32(p_skills_data + 0x00u, 0u);
    float new_xp = 123.5f;
    uint32_t xp_bits = 0; memcpy(&xp_bits, &new_xp, 4);
    uint32_t xp_v = gmalloc(8u); P32(xp_v, SKSE_VM_FLOAT); P32(xp_v + 4u, xp_bits);
    call_papyrus(&cpu, "Game", "SetPlayerExperience", 0, 1, &xp_v, res);
    call_papyrus(&cpu, "Game", "GetPlayerExperience", 0, 0, NULL, res);
    assert(G32(res) == SKSE_VM_FLOAT && G32(res + 4u) == xp_bits);

    P32(0x01B2E3A8u, gmalloc(0x40u)); /* BGSSaveLoadManager* */
    g_mock_savegame_count = 0;
    call_papyrus(&cpu, "Game", "SaveGame", 0, 1, (uint32_t[1]){ make_vm_val_str("SKSETestSave") }, res);
    assert(g_mock_savegame_count == 0u); /* must defer, never call synchronously inside Papyrus */
    skse_process_deferred_tasks(&cpu);
    assert(g_mock_savegame_count == 1u && strcmp(g_mock_savegame_last, "SKSETestSave") == 0);
    skse_process_deferred_tasks(&cpu);
    assert(g_mock_savegame_count == 1u);

    g_mock_loadgame_count = 0;
    call_papyrus(&cpu, "Game", "LoadGame", 0, 1, (uint32_t[1]){ make_vm_val_str("SKSETestSave") }, res);
    assert(g_mock_loadgame_count == 0u);
    skse_process_deferred_tasks(&cpu);
    assert(g_mock_loadgame_count == 1u && strcmp(g_mock_loadgame_last, "SKSETestSave") == 0);
    skse_process_deferred_tasks(&cpu);
    assert(g_mock_loadgame_count == 1u);

    /* 10. GameData.GetAllAmmo (bit 1 kNonPlayable vs bit 2 Non-Bolt),
           ObjectReference aliases (+0x04), Actor.IsSwimming (+0x68) */
    uint32_t ammo_arr = gmalloc(8u), ammo_ok = gmalloc(0xA0u), ammo_np = gmalloc(0xA0u);
    MEM[ammo_ok + 0x12u] = 0x2Au; P32(ammo_ok + 0x0Cu, 0x0001397Du); P32(ammo_ok + 0x90u, 0x04u); /* Non-Bolt arrow, playable */
    MEM[ammo_np + 0x12u] = 0x2Au; P32(ammo_np + 0x0Cu, 0x0001397Eu); P32(ammo_np + 0x90u, 0x06u); /* Non-Playable */
    P32(ammo_arr + 0u, ammo_ok); P32(ammo_arr + 4u, ammo_np);
    P32(dh + 0x08u + 0x2Au * 12u + 0u, ammo_arr);
    P32(dh + 0x08u + 0x2Au * 12u + 8u, 2u);
    uint32_t no_kw = gmalloc(8u); P32(no_kw, (MOCK_TYPED_TI_BASE + 0x04u * 8u) | 1u); P32(no_kw + 4u, 0u);
    call_papyrus(&cpu, "GameData", "GetAllAmmo", 0, 3,
                 (uint32_t[3]){ make_vm_val_str(""), no_kw, make_vm_val_bool(1) }, res);
    uint32_t gd_ammo_out = G32(res + 4u);
    assert(gd_ammo_out && G32(gd_ammo_out + 0x08u) == 1u);

    /* ExtraAliasInstanceArray: 12-byte BGSRefAliasInstanceData (+0x00 quest, +0x04 BGSRefAlias*) */
    uint32_t ref_ex_al = gmalloc(0x20u), ref_al_ent = gmalloc(4u), ref_inst = gmalloc(12u), ref_al = gmalloc(0x20u);
    P32(ref_al + 0x00u, 0x010A3A74u); /* BGSRefAlias vtable */
    P32(ref_inst + 0x00u, qst); P32(ref_inst + 0x04u, ref_al); P32(ref_inst + 0x08u, 0u);
    P32(ref_al_ent, ref_inst);
    P32(ref_ex_al + 0x00u, 0x01079AB8u);
    P32(ref_ex_al + 0x08u, ref_al_ent); P32(ref_ex_al + 0x10u, 1u);
    P32(MOCK_PLAYER_FORM_VA + 0x48u, ref_ex_al);
    call_papyrus(&cpu, "ObjectReference", "GetNumReferenceAliases", act_v, 0, NULL, res);
    assert(G32(res + 4u) == 1u);
    uint32_t ra_before = g_pack_refalias_count;
    call_papyrus(&cpu, "ObjectReference", "GetNthReferenceAlias", act_v, 1, &zero_idx, res);
    assert(g_pack_refalias_count == ra_before + 1u);
    assert(G32(res + 0u) == MOCK_TYPED_TI_BASE + 0x89u * 8u);
    assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == ref_al);
    call_papyrus(&cpu, "ObjectReference", "GetReferenceAliases", act_v, 0, NULL, res);
    assert(G32(res + 4u) && G32(G32(res + 4u) + 0x08u) == 1u);

    /* Actor.IsSwimming reads ActorState::flags1 (+0x68 bit 0x0400), not +0x5C */
    P32(MOCK_PLAYER_FORM_VA + 0x5Cu, 0x0400u);
    P32(MOCK_PLAYER_FORM_VA + 0x68u, 0u);
    call_papyrus(&cpu, "Actor", "IsSwimming", act_v, 0, NULL, res);
    assert(G32(res + 4u) == 0u);
    P32(MOCK_PLAYER_FORM_VA + 0x68u, 0x0400u);
    call_papyrus(&cpu, "Actor", "IsSwimming", act_v, 0, NULL, res);
    assert(G32(res + 4u) == 1u);
    P32(MOCK_PLAYER_FORM_VA + 0x68u, 0u);

    /* 11. All remaining stubs (Groups A-I) */
    /* Group A: Game.GetModAuthor / GetModDescription / GetModDependencyCount / GetNthModDependency */
    {
        uint32_t mf0 = gmalloc(0x430u), mf1 = gmalloc(0x430u), mp_arr = gmalloc(8u);
        uint32_t mn0 = gmalloc(8u), mn1 = gmalloc(8u);
        P32(mf0 + 0x20u, 0); memcpy(MEM + mf0 + 0x20u, "Skyrim.esm", 11);
        MEM[mf0 + 0x40Cu] = 0u;
        P32(mf1 + 0x20u, 0); memcpy(MEM + mf1 + 0x20u, "TestMod.esp", 12);
        MEM[mf1 + 0x40Cu] = 1u;
        P32(mf1 + 0x410u, skse_guest_cstr("ModAuthor"));
        P32(mf1 + 0x418u, skse_guest_cstr("ModDescription"));
        P32(mp_arr + 0u, mf0);
        P32(mf1 + 0x3FCu, 1u);
        P32(mf1 + 0x400u, mp_arr);
        P32(mn0, mf0); P32(mn0 + 4u, mn1);
        P32(mn1, mf1); P32(mn1 + 4u, 0u);
        P32(dh + 0x694u, mf0); P32(dh + 0x698u, mn1);
        call_papyrus(&cpu, "Game", "GetModAuthor", 0, 1, (uint32_t[1]){ make_vm_val_int(1) }, res);
        assert(strcmp(GSTR(G32(res + 4u)), "ModAuthor") == 0);
        call_papyrus(&cpu, "Game", "GetModDescription", 0, 1, (uint32_t[1]){ make_vm_val_int(1) }, res);
        assert(strcmp(GSTR(G32(res + 4u)), "ModDescription") == 0);
        call_papyrus(&cpu, "Game", "GetModDependencyCount", 0, 1, (uint32_t[1]){ make_vm_val_int(1) }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "Game", "GetNthModDependency", 0, 2, (uint32_t[2]){ make_vm_val_int(1), make_vm_val_int(0) }, res);
        assert(G32(res + 4u) == 0u);
    }

    /* Group B: GetCameraState / IsObjectFavorited / GetEnableParent */
    {
        uint32_t cam = gmalloc(0x40u), cst = gmalloc(0x20u);
        P32(cst + 0x0Cu, 9u);
        P32(cam + 0x20u, cst);
        P32(TESV_PLAYERCAMERA_PTR, cam);
        call_papyrus(&cpu, "Game", "GetCameraState", 0, 0, NULL, res);
        assert(G32(res + 4u) == 9u);
        P32(cam + 0x20u, 0u);
        call_papyrus(&cpu, "Game", "GetCameraState", 0, 0, NULL, res);
        assert((int32_t)G32(res + 4u) == -1);
        P32(cam + 0x20u, cst);

        uint32_t mfav = gmalloc(0x30u), fsp = gmalloc(4u);
        P32(fsp, spl);
        P32(mfav + 0x08u, fsp); P32(mfav + 0x10u, 1u);
        P32(TESV_MAGICFAVORITES_PTR, mfav);
        call_papyrus(&cpu, "Game", "IsObjectFavorited", 0, 1, &spl_v, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "Game", "IsObjectFavorited", 0, 1, &armo_v, res);
        assert(G32(res + 4u) == 0u);

        uint32_t ep_ex = gmalloc(0x18u);
        P32(ep_ex + 0x00u, 0x01079928u); /* ExtraEnableStateParent */
        P32(ep_ex + 0x0Cu, 0x00100001u);
        P32(ep_ex + 0x04u, G32(tref + 0x48u));
        P32(tref + 0x48u, ep_ex);
        g_mock_handle_target_va = tref;
        P32(tref + 0x18u, 1u);
        call_papyrus(&cpu, "ObjectReference", "GetEnableParent", tref_v, 0, NULL, res);
        assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == tref);
    }

    /* Group C: ObjectReference.GetTotalArmorWeight (ignores weapons, combines base + delta) */
    {
        uint32_t box = gmalloc(0x300u), box_base = gmalloc(0x300u), box_cntr = box_base + 0x200u;
        uint32_t w_arm = gmalloc(0x300u), w_weap = gmalloc(0x300u);
        float aw = 12.5f, ww = 99.0f;
        uint32_t aw_b = 0, ww_b = 0; memcpy(&aw_b, &aw, 4); memcpy(&ww_b, &ww, 4);
        MEM[w_arm + 0x12u] = 0x1Au; P32(w_arm + 0x200u + 0x04u, aw_b);
        MEM[w_weap + 0x12u] = 0x29u; P32(w_weap + 0x200u + 0x04u, ww_b);
        MEM[box + 0x12u] = 0x3Du;
        P32(box + 0x24u, box_base);
        uint32_t c_ents = gmalloc(8u), ce0 = gmalloc(8u), ce1 = gmalloc(8u);
        P32(ce0 + 0u, 1u); P32(ce0 + 4u, w_arm);
        P32(ce1 + 0u, 2u); P32(ce1 + 4u, w_weap);
        P32(c_ents + 0u, ce0); P32(c_ents + 4u, ce1);
        P32(box_cntr + 4u, c_ents); P32(box_cntr + 8u, 2u);
        /* Add +1 armor via ExtraContainerChanges delta => net 2 * 12.5 = 25.0 */
        uint32_t cc = gmalloc(0x10u), cc_dat = gmalloc(8u), node0 = gmalloc(8u), ient = gmalloc(12u);
        P32(cc + 0x00u, 0x01079D4Cu);
        P32(cc + 0x08u, cc_dat);
        P32(cc_dat + 0x00u, node0);
        P32(node0 + 0x00u, ient);
        P32(ient + 0x00u, w_arm);
        P32(ient + 0x08u, 1u);
        P32(box + 0x48u, cc);
        call_papyrus(&cpu, "ObjectReference", "GetTotalArmorWeight", make_vm_val_obj_handle(0x4010ULL, box), 0, NULL, res);
        float tot_aw = 0.0f; memcpy(&tot_aw, MEM + res + 4u, 4);
        assert(fabsf(tot_aw - 25.0f) < 0.01f);
    }

    /* Group D: Player TintMasks (12 functions) */
    {
        uint32_t tm_arr = gmalloc(8u), tm0 = gmalloc(0x10u), tm1 = gmalloc(0x10u);
        uint32_t tx0 = gmalloc(8u), tx1 = gmalloc(8u);
        P32(tx0 + 4u, skse_guest_cstr("tint0.dds"));
        P32(tx1 + 4u, skse_guest_cstr("tint1.dds"));
        P32(tm0 + 0x00u, tx0); P32(tm0 + 0x04u, 0x80332211u);
        { float a = 128.0f / 255.0f; uint32_t ab = 0; memcpy(&ab, &a, 4); P32(tm0 + 0x08u, ab); }
        P32(tm0 + 0x0Cu, 1u);
        P32(tm1 + 0x00u, tx1); P32(tm1 + 0x04u, 0xFF665544u);
        { float a = 1.0f; uint32_t ab = 0; memcpy(&ab, &a, 4); P32(tm1 + 0x08u, ab); }
        P32(tm1 + 0x0Cu, 6u);
        P32(tm_arr + 0u, tm0); P32(tm_arr + 4u, tm1);
        P32(MOCK_PLAYER_FORM_VA + 0x6E8u, tm_arr);
        P32(MOCK_PLAYER_FORM_VA + 0x6F0u, 2u);
        P32(MOCK_PLAYER_FORM_VA + 0x6F4u, 0u);

        call_papyrus(&cpu, "Game", "GetNumTintMasks", 0, 0, NULL, res);
        assert(G32(res + 4u) == 2u);
        call_papyrus(&cpu, "Game", "GetNumTintsByType", 0, 1, (uint32_t[1]){ make_vm_val_int(6) }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "Game", "GetNthTintMaskType", 0, 1, (uint32_t[1]){ make_vm_val_int(1) }, res);
        assert(G32(res + 4u) == 6u);
        call_papyrus(&cpu, "Game", "GetNthTintMaskColor", 0, 1, (uint32_t[1]){ make_vm_val_int(0) }, res);
        assert(G32(res + 4u) == 0x80112233u);
        call_papyrus(&cpu, "Game", "SetTintMaskColor", 0, 3,
                     (uint32_t[3]){ make_vm_val_int((int32_t)0xFF123456u), make_vm_val_int(6), make_vm_val_int(0) }, res);
        call_papyrus(&cpu, "Game", "GetTintMaskColor", 0, 2,
                     (uint32_t[2]){ make_vm_val_int(6), make_vm_val_int(0) }, res);
        assert(G32(res + 4u) == 0xFF123456u);
        call_papyrus(&cpu, "Game", "SetNthTintMaskTexturePath", 0, 2,
                     (uint32_t[2]){ make_vm_val_str("new_tint.dds"), make_vm_val_int(0) }, res);
        call_papyrus(&cpu, "Game", "GetNthTintMaskTexturePath", 0, 1, (uint32_t[1]){ make_vm_val_int(0) }, res);
        assert(strcmp(GSTR(G32(res + 4u)), "new_tint.dds") == 0);
        call_papyrus(&cpu, "Game", "UpdateTintMaskColors", 0, 0, NULL, res);
        assert(g_mock_tint_update_count == 1u);
    }

    /* Group E: HeadParts, OverlayHeadParts, FaceGen, Weight, HairColor, ThirdPerson */
    {
        uint32_t hp0 = gmalloc(0x50u), hp1 = gmalloc(0x50u), hp_arr = gmalloc(4u);
        MEM[hp0 + 0x12u] = 0x0Cu; P32(hp0 + 0x3Cu, 2u);
        MEM[hp1 + 0x12u] = 0x0Cu; P32(hp1 + 0x3Cu, 2u);
        P32(hp_arr + 0u, hp0);
        P32(npc + 0x14Cu, hp_arr); MEM[npc + 0x150u] = 1u;
        P32(MOCK_PLAYER_FORM_VA + 0x24u, npc);
        P32(actor_vt + 0x184u, MOCK_GET_FG_NINODE_VA);
        P32(actor_vt + 0x18Cu, MOCK_GET_FG_ANIM_VA);

        g_mock_ov_hp_arr = gmalloc(4u); P32(g_mock_ov_hp_arr, hp1); g_mock_ov_hp_cnt = 1u;
        call_papyrus(&cpu, "ActorBase", "GetNumOverlayHeadParts", npc_v, 0, NULL, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "ActorBase", "GetNthOverlayHeadPart", npc_v, 1, &zero_idx, res);
        assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == hp1);
        call_papyrus(&cpu, "ActorBase", "GetIndexOfOverlayHeadPartByType", npc_v, 1,
                     (uint32_t[1]){ make_vm_val_int(2) }, res);
        assert(G32(res + 4u) == 0u);

        call_papyrus(&cpu, "Actor", "ChangeHeadPart", act_v, 1,
                     (uint32_t[1]){ make_vm_val_obj_handle(0x4011ULL, hp1) }, res);
        assert(G32(G32(npc + 0x14Cu)) == hp1 && g_mock_fg_headpart_count == 1u);
        assert(g_mock_fg_last_old_hp == hp0 && g_mock_fg_last_new_hp == hp1);

        call_papyrus(&cpu, "Actor", "UpdateWeight", act_v, 1, (uint32_t[1]){ make_vm_val_float(0.5f) }, res);
        assert(g_mock_fg_weight_count == 1u && fabsf(g_mock_fg_weight_delta - 0.5f) < 0.001f);
        assert(g_mock_fg_regen_count == 1u && g_mock_thirdperson_count == 1u);

        call_papyrus(&cpu, "Actor", "RegenerateHead", act_v, 0, NULL, res);
        assert(g_mock_fg_regen_count == 2u);
        MEM[MOCK_FG_ANIM_DATA_VA + 0x1A6u] = 1u;
        call_papyrus(&cpu, "Actor", "ResetExpressionOverrides", act_v, 0, NULL, res);
        assert(MEM[MOCK_FG_ANIM_DATA_VA + 0x1A6u] == 0u && g_mock_fg_reset_expr_count == 1u);

        uint32_t hd = gmalloc(8u);
        P32(hd + 0u, cf); P32(npc + 0x110u, hd);
        call_papyrus(&cpu, "Game", "UpdateHairColor", 0, 0, NULL, res);
        assert(g_mock_hair_update_count == 1u);
        assert(fabsf(g_mock_hair_rgb[0] - (0x44 / 255.0f)) < 0.01f);
        call_papyrus(&cpu, "Game", "UpdateThirdPerson", 0, 0, NULL, res);
        assert(g_mock_thirdperson_count == 2u);
    }

    /* Group F: CreateEnchantment (ObjectReference & WornObject) */
    {
        P32(TESV_CREATEDOBJMGR_PTR, gmalloc(0x90u));
        g_mock_created_ench_va = ench_a;
        uint32_t sw_ref = gmalloc(0x80u), sw_base = gmalloc(0x40u);
        MEM[sw_ref + 0x12u] = 0x3Du; P32(sw_ref + 0x24u, sw_base);
        MEM[sw_base + 0x12u] = 0x29u; /* kWeapon */
        MEM[mgef + 0x12u] = 0x12u;     /* kMagicEffect */

        uint32_t e_arr = gmalloc(0x1C), m_arr = gmalloc(0x1C), a_arr = gmalloc(0x1C), d_arr = gmalloc(0x1C);
        P32(e_arr + 8u, 1u); P32(m_arr + 8u, 1u); P32(a_arr + 8u, 1u); P32(d_arr + 8u, 1u);
        P32(e_arr + 0x14u, SKSE_VM_IDENT); P32(e_arr + 0x18u, G32(mgef_v + 4u));
        uint32_t mg_b = 0; float mg_f = 25.0f; memcpy(&mg_b, &mg_f, 4);
        P32(m_arr + 0x14u, SKSE_VM_FLOAT); P32(m_arr + 0x18u, mg_b);
        P32(a_arr + 0x14u, SKSE_VM_INT);   P32(a_arr + 0x18u, 5u);
        P32(d_arr + 0x14u, SKSE_VM_INT);   P32(d_arr + 0x18u, 10u);
        uint32_t e_v = gmalloc(8), m_v = gmalloc(8), a_v = gmalloc(8), d_v = gmalloc(8);
        P32(e_v, SKSE_VM_VAR_ARR); P32(e_v + 4, e_arr);
        P32(m_v, SKSE_VM_FLOAT_ARR); P32(m_v + 4, m_arr);
        P32(a_v, SKSE_VM_INT_ARR); P32(a_v + 4, a_arr);
        P32(d_v, SKSE_VM_INT_ARR); P32(d_v + 4, d_arr);

        uint32_t sw_v = make_vm_val_obj_handle(0x4012ULL, sw_ref);
        call_papyrus(&cpu, "ObjectReference", "CreateEnchantment", sw_v, 5,
                     (uint32_t[5]){ make_vm_val_float(500.0f), e_v, m_v, a_v, d_v }, res);
        assert(g_mock_created_ench_fn == 0x00689D30u && g_mock_ench_eff_cnt == 1u);
        assert(g_mock_ench_mgef0 == mgef && fabsf(g_mock_ench_mag0 - 25.0f) < 0.01f);
        call_papyrus(&cpu, "ObjectReference", "GetEnchantment", sw_v, 0, NULL, res);
        assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == ench_a);
    }

    /* Group G: NetImmerse.SetNodeTextureSet */
    {
        uint32_t ts = gmalloc(0x40u), sp = gmalloc(0x60u), mat = gmalloc(0x80u), mat_vt = gmalloc(0x40u);
        MEM[ts + 0x12u] = 0x07u;
        P32(ni_vt + 0x20u, MOCK_NI_AS_GEOM_VA);
        P32(ni_vt + 0x1Cu, MOCK_NI_GET_GDATA_VA);
        P32(root_ni + 0xACu, sp);
        P32(sp + 0x3Cu, mat);
        P32(mat + 0x00u, mat_vt);
        P32(mat_vt + 0x24u, MOCK_MAT_UPDATE_VA);
        g_mock_texset_calls = 0u; g_mock_texset_last_bs = 0u;
        call_papyrus(&cpu, "NetImmerse", "SetNodeTextureSet", 0, 4,
                     (uint32_t[4]){ actor_ni_v, make_vm_val_str(""), make_vm_val_obj_handle(0x4013ULL, ts), make_vm_val_bool(0) }, res);
        assert(g_mock_texset_last_bs == 0x01842000u && g_mock_texset_calls == 2u);
    }

    /* Group H: UI.OpenCustomMenu / CloseCustomMenu + thunk */
    {
        uint32_t gh = gmalloc(0x10u), gh_vt = gmalloc(0x40u);
        P32(gh, gh_vt); P32(gh_vt + 0x28u, MOCK_GHEAP_ALLOC_VA);
        P32(TESV_GHEAP_PTR, gh);
        P32(TESV_UIMESSAGEQUEUE_PTR, gmalloc(0x20u));
        P32(TESV_SCALEFORMMGR_PTR, gmalloc(0x20u));
        call_papyrus(&cpu, "UI", "OpenCustomMenu", 0, 2,
                     (uint32_t[2]){ make_vm_val_str("Interface/FaderMenu.swf"), make_vm_val_int(0x12) }, res);
        assert(g_mock_custom_menu_reg_count == 1u && g_mock_custom_menu_open == 1);
        assert(g_mock_menu_creator_va == SKSE_THUNK_CUSTOMMENU_CREATE);
        uint32_t created_menu = skse_call_cdecl(&cpu, g_mock_menu_creator_va, 0, NULL);
        assert(created_menu != 0u && strcmp(g_mock_loadmovie_last, "FaderMenu") == 0);
        assert(G32(created_menu + 0x08u) == MOCK_MOVIE_VA && G32(created_menu + 0x10u) == 0x12u);
        call_papyrus(&cpu, "UI", "CloseCustomMenu", 0, 0, NULL, res);
        assert(g_mock_custom_menu_open == 0 && g_mock_uimsg_last_type == 3u);
    }

    /* Group I: Input.TapKey + CameraState / CrosshairRef / ActorAction events */
    {
        g_queued_count = 0;
        call_papyrus(&cpu, "Form", "RegisterForKey", ring_self, 1, (uint32_t[1]){ make_vm_val_int(57) }, res);
        call_papyrus(&cpu, "Input", "TapKey", 0, 1, (uint32_t[1]){ make_vm_val_int(57) }, res);
        assert(g_queued_count == 2 &&
               strcmp(g_queued[0].name, "OnKeyDown") == 0 &&
               strcmp(g_queued[1].name, "OnKeyUp") == 0);

        g_queued_count = 0;
        call_papyrus(&cpu, "Form", "RegisterForCameraState", ring_self, 0, NULL, res);
        call_papyrus(&cpu, "Form", "RegisterForCrosshairRef", ring_self, 0, NULL, res);
        call_papyrus(&cpu, "Form", "RegisterForActorAction", ring_self, 1, (uint32_t[1]){ make_vm_val_int(7) }, res);
        uint32_t cpd = gmalloc(0x18u);
        P32(cpd + 0x04u, 0u); P32(cpd + 0x0Cu, 0u);
        P32(0x01B115D8u, cpd);
        P32(G32(TESV_PLAYERCAMERA_PTR) + 0x20u, gmalloc(0x20u));
        P32(G32(G32(TESV_PLAYERCAMERA_PTR) + 0x20u) + 0x0Cu, 0u);
        P32(MOCK_PLAYER_FORM_VA + 0x6Cu, 0u);
        skse_process_deferred_tasks(&cpu); /* primes baselines without spurious change events */
        assert(g_queued_count == 0);

        P32(G32(G32(TESV_PLAYERCAMERA_PTR) + 0x20u) + 0x0Cu, 9u);
        P32(cpd + 0x04u, 0x00100001u);
        g_mock_handle_target_va = tref;
        P32(tref + 0x18u, 1u);
        P32(MOCK_PLAYER_FORM_VA + 0x6Cu, (3u << 5));
        skse_process_deferred_tasks(&cpu);
        assert(g_queued_count == 3);
        assert(strcmp(g_queued[0].name, "OnPlayerCameraState") == 0 && g_queued[0].ints[0] == 0 && g_queued[0].ints[1] == 9);
        assert(strcmp(g_queued[1].name, "OnCrosshairRefChange") == 0);
        assert(strcmp(g_queued[2].name, "OnActorAction") == 0 && g_queued[2].ints[0] == 7);
    }

    /* Group J: Native SKSE Plugins (SKSE.GetPluginVersion, ConsoleUtil, FISS, MfgConsoleFunc) */
    {
        /* 1. Plugin Registry via SKSE.GetPluginVersion */
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("ConsoleUtil") }, res);
        assert((int32_t)G32(res + 4u) == 3);
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("consoleutil") }, res);
        assert((int32_t)G32(res + 4u) == 3);
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("FISS") }, res);
        assert((int32_t)G32(res + 4u) == 1);
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("mfgconsole") }, res);
        assert((int32_t)G32(res + 4u) == 1);
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("NonExistentPlugin") }, res);
        assert((int32_t)G32(res + 4u) == -1);

        /* 2. ConsoleUtil */
        P32(0x01310630u, 0u);       /* invalid handle sentinel */
        P32(0x01B3E6ECu, 0u);       /* g_consoleSelectedRefHandle */
        P32(0x01B3E6E4u, 0xCAFEBABEu);
        uint32_t clog = gmalloc(0x410u);
        P32(0x01B10B58u, clog);

        call_papyrus(&cpu, "ConsoleUtil", "GetVersion", 0, 0, NULL, res);
        assert((int32_t)G32(res + 4u) == 3);

        call_papyrus(&cpu, "ConsoleUtil", "SetSelectedReference", 0, 1, (uint32_t[1]){ act_v }, res);
        assert(G32(0x01B3E6ECu) == 0x00100001u);
        call_papyrus(&cpu, "ConsoleUtil", "GetSelectedReference", 0, 0, NULL, res);
        assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == MOCK_PLAYER_FORM_VA);

        g_mock_script_ctor_calls = g_mock_script_init_calls = g_mock_script_run_calls = g_mock_script_dtor_calls = 0;
        g_mock_script_ctx_seen = g_mock_script_target_seen = 0;
        call_papyrus(&cpu, "ConsoleUtil", "ExecuteCommand", 0, 1, (uint32_t[1]){ make_vm_val_str("player.additem f 77") }, res);
        assert(g_mock_script_ctor_calls == 1u && g_mock_script_init_calls == 1u &&
               g_mock_script_run_calls == 1u && g_mock_script_dtor_calls == 1u);
        assert(strcmp(g_mock_script_last_cmd, "player.additem f 77") == 0);
        assert(g_mock_script_ctx_seen == 0xCAFEBABEu && g_mock_script_target_seen == MOCK_PLAYER_FORM_VA);

        call_papyrus(&cpu, "ConsoleUtil", "PrintMessage", 0, 1, (uint32_t[1]){ make_vm_val_str("msg %s 100%") }, res);
        call_papyrus(&cpu, "ConsoleUtil", "ReadMessage", 0, 0, NULL, res);
        assert(strcmp(GSTR(G32(res + 4u)), "msg %s 100%") == 0);

        uint32_t none_v = gmalloc(8u);
        P32(none_v, 0u); P32(none_v + 4u, 0u);
        call_papyrus(&cpu, "ConsoleUtil", "SetSelectedReference", 0, 1, (uint32_t[1]){ none_v }, res);
        assert(G32(0x01B3E6ECu) == 0u);
        call_papyrus(&cpu, "ConsoleUtil", "GetSelectedReference", 0, 0, NULL, res);
        assert(skse_unpack_form(&cpu, res, MOCK_REG_VA) == 0u);

        /* 3. FISS */
        char fiss_root[256];
        snprintf(fiss_root, sizeof(fiss_root), "/tmp/skse_fiss_unit_%d", (int)getpid());
        setenv("SKYRIM_ROOT", fiss_root, 1);
        uint32_t fiss_q = gmalloc(0x40u);
        MEM[fiss_q + 0x12u] = 0x4Du; /* QUST */
        uint32_t fiss_self = make_vm_val_obj_handle(0x4099ULL, fiss_q);

        call_papyrus(&cpu, "FISSInterface", "getVersion", fiss_self, 0, NULL, res);
        assert(strcmp(GSTR(G32(res + 4u)), "1.21") == 0);

        call_papyrus(&cpu, "FISSInterface", "beginSave", fiss_self, 2,
                     (uint32_t[2]){ make_vm_val_str("sub/test.xml"), make_vm_val_str("UnitMod & <Co>") }, res);
        call_papyrus(&cpu, "FISSInterface", "saveBool", fiss_self, 2,
                     (uint32_t[2]){ make_vm_val_str("bFlag"), make_vm_val_bool(1) }, res);
        call_papyrus(&cpu, "FISSInterface", "saveInt", fiss_self, 2,
                     (uint32_t[2]){ make_vm_val_str("iCount"), make_vm_val_int(-42) }, res);
        call_papyrus(&cpu, "FISSInterface", "saveFloat", fiss_self, 2,
                     (uint32_t[2]){ make_vm_val_str("fRatio"), make_vm_val_float(3.25f) }, res);
        call_papyrus(&cpu, "FISSInterface", "saveString", fiss_self, 2,
                     (uint32_t[2]){ make_vm_val_str("sText"), make_vm_val_str("A & <B> \"C\" 'D'") }, res);
        call_papyrus(&cpu, "FISSInterface", "xmlToString", fiss_self, 0, NULL, res);
        assert(strstr(GSTR(G32(res + 4u)), "<ModName>UnitMod &amp; &lt;Co&gt;</ModName>") != NULL);
        call_papyrus(&cpu, "FISSInterface", "endSave", fiss_self, 0, NULL, res);
        assert(strcmp(GSTR(G32(res + 4u)), "") == 0);

        call_papyrus(&cpu, "FISSInterface", "beginLoad", fiss_self, 1,
                     (uint32_t[1]){ make_vm_val_str("sub/test.xml") }, res);
        call_papyrus(&cpu, "FISSInterface", "loadBool", fiss_self, 1,
                     (uint32_t[1]){ make_vm_val_str("bflag") }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "FISSInterface", "loadInt", fiss_self, 1,
                     (uint32_t[1]){ make_vm_val_str("iCount") }, res);
        assert((int32_t)G32(res + 4u) == -42);
        call_papyrus(&cpu, "FISSInterface", "loadFloat", fiss_self, 1,
                     (uint32_t[1]){ make_vm_val_str("fRatio") }, res);
        { float lf = 0.0f; memcpy(&lf, MEM + res + 4u, 4); assert(fabsf(lf - 3.25f) < 0.001f); }
        call_papyrus(&cpu, "FISSInterface", "loadString", fiss_self, 1,
                     (uint32_t[1]){ make_vm_val_str("sText") }, res);
        assert(strcmp(GSTR(G32(res + 4u)), "A & <B> \"C\" 'D'") == 0);
        call_papyrus(&cpu, "FISSInterface", "endLoad", fiss_self, 0, NULL, res);
        assert(strcmp(GSTR(G32(res + 4u)), "") == 0);

        /* Path traversal & missing file error paths */
        call_papyrus(&cpu, "FISSInterface", "beginSave", fiss_self, 2,
                     (uint32_t[2]){ make_vm_val_str("../../escape.xml"), make_vm_val_str("Bad") }, res);
        call_papyrus(&cpu, "FISSInterface", "endSave", fiss_self, 0, NULL, res);
        assert(strlen(GSTR(G32(res + 4u))) > 0);
        call_papyrus(&cpu, "FISSInterface", "beginLoad", fiss_self, 1,
                     (uint32_t[1]){ make_vm_val_str("missing_file_xyz.xml") }, res);
        call_papyrus(&cpu, "FISSInterface", "endLoad", fiss_self, 0, NULL, res);
        assert(strlen(GSTR(G32(res + 4u))) > 0);

        {
            char rm_cmd[320];
            snprintf(rm_cmd, sizeof(rm_cmd), "rm -rf '%s'", fiss_root);
            if (system(rm_cmd) != 0) assert(0);
        }

        /* 4. MfgConsoleFunc */
        uint32_t expr_vals = gmalloc(17u * 4u), mod_vals = gmalloc(17u * 4u), ph_vals = gmalloc(16u * 4u);
        P32(MOCK_FG_ANIM_DATA_VA + 0x88u + 0x0Cu, expr_vals); P32(MOCK_FG_ANIM_DATA_VA + 0x88u + 0x10u, 17u);
        P32(MOCK_FG_ANIM_DATA_VA + 0xA0u + 0x0Cu, mod_vals);  P32(MOCK_FG_ANIM_DATA_VA + 0xA0u + 0x10u, 17u);
        P32(MOCK_FG_ANIM_DATA_VA + 0xD0u + 0x0Cu, ph_vals);   P32(MOCK_FG_ANIM_DATA_VA + 0xD0u + 0x10u, 16u);
        {
            float e3 = 0.65f; uint32_t eb = 0; memcpy(&eb, &e3, 4);
            P32(expr_vals + 3u * 4u, eb);
        }
        call_papyrus(&cpu, "MfgConsoleFunc", "GetExpression", 0, 1, (uint32_t[1]){ act_v }, res);
        assert((int32_t)G32(res + 4u) == 3);
        call_papyrus(&cpu, "MfgConsoleFunc", "GetExpressionValue", 0, 1, (uint32_t[1]){ act_v }, res);
        assert((int32_t)G32(res + 4u) == 65);

        call_papyrus(&cpu, "MfgConsoleFunc", "SetPhonemeModifier", 0, 4,
                     (uint32_t[4]){ act_v, make_vm_val_int(0), make_vm_val_int(5), make_vm_val_int(75) }, res);
        assert(G32(res + 4u) == 1u && MEM[MOCK_FG_ANIM_DATA_VA + 0xD0u + 0x14u] == 1u);
        call_papyrus(&cpu, "MfgConsoleFunc", "GetPhoneme", 0, 2,
                     (uint32_t[2]){ act_v, make_vm_val_int(5) }, res);
        assert((int32_t)G32(res + 4u) == 75);

        call_papyrus(&cpu, "MfgConsoleFunc", "SetModifier", 0, 3,
                     (uint32_t[3]){ act_v, make_vm_val_int(3), make_vm_val_int(40) }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "MfgConsoleFunc", "GetPhonemeModifier", 0, 3,
                     (uint32_t[3]){ act_v, make_vm_val_int(1), make_vm_val_int(3) }, res);
        assert((int32_t)G32(res + 4u) == 40);

        /* Out-of-bounds id returns false / -1 */
        call_papyrus(&cpu, "MfgConsoleFunc", "SetPhonemeModifier", 0, 4,
                     (uint32_t[4]){ act_v, make_vm_val_int(0), make_vm_val_int(99), make_vm_val_int(50) }, res);
        assert(G32(res + 4u) == 0u);
        call_papyrus(&cpu, "MfgConsoleFunc", "GetPhoneme", 0, 2,
                     (uint32_t[2]){ act_v, make_vm_val_int(-1) }, res);
        assert((int32_t)G32(res + 4u) == -1);

        g_mock_fg_reset_expr_count = 0;
        MEM[MOCK_FG_ANIM_DATA_VA + 0x1A6u] = 1u;
        call_papyrus(&cpu, "MfgConsoleFunc", "Reset", 0, 1, (uint32_t[1]){ act_v }, res);
        assert(G32(res + 4u) == 1u && MEM[MOCK_FG_ANIM_DATA_VA + 0x1A6u] == 0u && g_mock_fg_reset_expr_count == 1u);
        call_papyrus(&cpu, "MfgConsoleFunc", "GetPhoneme", 0, 2, (uint32_t[2]){ act_v, make_vm_val_int(5) }, res);
        assert((int32_t)G32(res + 4u) == 0);
        call_papyrus(&cpu, "MfgConsoleFunc", "GetModifier", 0, 2, (uint32_t[2]){ act_v, make_vm_val_int(3) }, res);
        assert((int32_t)G32(res + 4u) == 0);
    }

    /* Stage 2 plugins: PapyrusUtil, StorageUtil, JsonUtil, MiscUtil, JContainers, skse_json, skse_cosave */
    {
        /* 1. Registry versions */
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("PapyrusUtil") }, res);
        assert((int32_t)G32(res + 4u) == 33);
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("StorageUtil") }, res);
        assert((int32_t)G32(res + 4u) == 33);
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("JContainers") }, res);
        assert((int32_t)G32(res + 4u) == 3);
        call_papyrus(&cpu, "SKSE", "GetPluginVersion", 0, 1, (uint32_t[1]){ make_vm_val_str("JC") }, res);
        assert((int32_t)G32(res + 4u) == 3);

        /* 2. skse_json unit test (escapes, unicode surrogate, nested DOM, round-trip, errors) */
        char jerr[128] = "";
        SKSEJson *jp = skse_json_parse("{\"a\":42,\"b\":3.5,\"s\":\"hi\\n\\\"\\u0041\\\"\",\"arr\":[true,null,-7]}", jerr, sizeof(jerr));
        assert(jp != NULL && jerr[0] == '\0');
        assert(skse_json_as_int(skse_json_obj_get(jp, "a", 0), 0) == 42);
        assert(fabs(skse_json_as_float(skse_json_obj_get(jp, "b", 0), 0.0) - 3.5) < 1e-6);
        assert(strcmp(skse_json_as_str(skse_json_obj_get(jp, "s", 0), ""), "hi\n\"A\"") == 0);
        SKSEJson *jarr = skse_json_obj_get(jp, "arr", 0);
        assert(skse_json_arr_len(jarr) == 3u && skse_json_as_int(skse_json_arr_get(jarr, 2u), 0) == -7);
        char *jtxt = skse_json_stringify(jp, 0);
        assert(jtxt != NULL);
        SKSEJson *jp2 = skse_json_parse(jtxt, jerr, sizeof(jerr));
        assert(jp2 != NULL && skse_json_as_int(skse_json_obj_get(jp2, "a", 0), 0) == 42);
        free(jtxt);
        skse_json_free(jp);
        skse_json_free(jp2);
        assert(skse_json_parse("{bad json", jerr, sizeof(jerr)) == NULL && jerr[0] != '\0');

        /* Register mod cache entry 0="Skyrim.esm" for portable FormRefs in StorageUtil/JsonUtil/JContainers/Cosave */
        skse_set_cached_mod_name_for_test(0u, "Skyrim.esm");

        /* Helper to build guest VMValue Int[] and Form arguments */
        uint32_t player_val = gmalloc(8u);
        {
            uint32_t pf = MOCK_PLAYER_FORM_VA;
            uint32_t h_va = gmalloc(8u);
            P32(h_va, 0x00000014u);
            uint32_t obj = gmalloc(0x20u);
            P32(obj + 0x10u, 0x14u);
            P32(obj + 0x18u, pf);
            P32(player_val + 0u, 0x00001000u);
            P32(player_val + 4u, obj);
        }
        uint32_t none_form_val = gmalloc(8u); /* NONE */

        /* 3. PapyrusUtil */
        call_papyrus(&cpu, "PapyrusUtil", "GetVersion", 0, 0, NULL, res);
        assert((int32_t)G32(res + 4u) == 33);
        call_papyrus(&cpu, "PapyrusUtil", "ClampInt", 0, 3,
                     (uint32_t[3]){ make_vm_val_int(50), make_vm_val_int(1), make_vm_val_int(10) }, res);
        assert((int32_t)G32(res + 4u) == 10);
        call_papyrus(&cpu, "PapyrusUtil", "WrapInt", 0, 3,
                     (uint32_t[3]){ make_vm_val_int(4), make_vm_val_int(2), make_vm_val_int(0) }, res);
        assert((int32_t)G32(res + 4u) == 1);
        call_papyrus(&cpu, "PapyrusUtil", "SignInt", 0, 2,
                     (uint32_t[2]){ make_vm_val_bool(1), make_vm_val_int(7) }, res);
        assert((int32_t)G32(res + 4u) == -7);

        call_papyrus(&cpu, "PapyrusUtil", "StringSplit", 0, 2,
                     (uint32_t[2]){ make_vm_val_str(" alpha , beta , gamma "), make_vm_val_str(",") }, res);
        uint32_t split_arr_v = gmalloc(8u);
        P32(split_arr_v, SKSE_VM_STRING_ARR); P32(split_arr_v + 4u, G32(res + 4u));
        assert(G32(G32(res + 4u) + 0x08u) == 3u);
        call_papyrus(&cpu, "PapyrusUtil", "StringJoin", 0, 2,
                     (uint32_t[2]){ split_arr_v, make_vm_val_str("|") }, res);
        assert(strcmp(GSTR(G32(res + 4u)), "alpha|beta|gamma") == 0);

        call_papyrus(&cpu, "PapyrusUtil", "IntArray", 0, 2,
                     (uint32_t[2]){ make_vm_val_int(3), make_vm_val_int(9) }, res);
        uint32_t ia_v = gmalloc(8u); P32(ia_v, SKSE_VM_INT_ARR); P32(ia_v + 4u, G32(res + 4u));
        call_papyrus(&cpu, "PapyrusUtil", "PushInt", 0, 2, (uint32_t[2]){ ia_v, make_vm_val_int(4) }, res);
        uint32_t ia2_v = gmalloc(8u); P32(ia2_v, SKSE_VM_INT_ARR); P32(ia2_v + 4u, G32(res + 4u));
        assert(G32(G32(res + 4u) + 0x08u) == 4u);
        call_papyrus(&cpu, "PapyrusUtil", "RemoveDupeInt", 0, 1, (uint32_t[1]){ ia2_v }, res);
        assert(G32(G32(res + 4u) + 0x08u) == 2u);
        call_papyrus(&cpu, "PapyrusUtil", "SortIntArray", 0, 2, (uint32_t[2]){ ia2_v, make_vm_val_bool(0) }, res);
        assert((int32_t)G32(G32(ia2_v + 4u) + 0x14u + 4u) == 4);

        /* 4. StorageUtil */
        call_papyrus(&cpu, "StorageUtil", "ClearAll", 0, 0, NULL, res);
        call_papyrus(&cpu, "StorageUtil", "SetIntValue", 0, 3,
                     (uint32_t[3]){ none_form_val, make_vm_val_str("su.k"), make_vm_val_int(100) }, res);
        call_papyrus(&cpu, "StorageUtil", "AdjustIntValue", 0, 3,
                     (uint32_t[3]){ none_form_val, make_vm_val_str("su.k"), make_vm_val_int(23) }, res);
        assert((int32_t)G32(res + 4u) == 123);
        call_papyrus(&cpu, "StorageUtil", "SetFormValue", 0, 3,
                     (uint32_t[3]){ player_val, make_vm_val_str("su.self"), player_val }, res);
        call_papyrus(&cpu, "StorageUtil", "GetFormValue", 0, 3,
                     (uint32_t[3]){ player_val, make_vm_val_str("su.self"), none_form_val }, res);
        assert(G32(res + 4u) != 0u);
        call_papyrus(&cpu, "StorageUtil", "IntListAdd", 0, 4,
                     (uint32_t[4]){ player_val, make_vm_val_str("su.list"), make_vm_val_int(30), make_vm_val_bool(1) }, res);
        call_papyrus(&cpu, "StorageUtil", "IntListAdd", 0, 4,
                     (uint32_t[4]){ player_val, make_vm_val_str("su.list"), make_vm_val_int(10), make_vm_val_bool(1) }, res);
        call_papyrus(&cpu, "StorageUtil", "IntListSort", 0, 2,
                     (uint32_t[2]){ player_val, make_vm_val_str("su.list") }, res);
        call_papyrus(&cpu, "StorageUtil", "IntListGet", 0, 3,
                     (uint32_t[3]){ player_val, make_vm_val_str("su.list"), make_vm_val_int(0) }, res);
        assert((int32_t)G32(res + 4u) == 10);
        uint32_t dst_copy_arr = gmalloc(8u);
        call_papyrus(&cpu, "PapyrusUtil", "IntArray", 0, 2, (uint32_t[2]){ make_vm_val_int(2), make_vm_val_int(0) }, res);
        P32(dst_copy_arr, SKSE_VM_INT_ARR); P32(dst_copy_arr + 4u, G32(res + 4u));
        call_papyrus(&cpu, "StorageUtil", "IntListCopy", 0, 3,
                     (uint32_t[3]){ player_val, make_vm_val_str("su.list"), dst_copy_arr }, res);
        assert(G32(res + 4u) == 1u && (int32_t)G32(G32(dst_copy_arr + 4u) + 0x14u + 12u) == 30);

        /* 5. JsonUtil, MiscUtil & skse_cosave with isolated temp dir */
        char st2_root[128];
        snprintf(st2_root, sizeof(st2_root), "/tmp/skse_test_st2_%d", (int)getpid());
        char prev_root2[512] = "";
        const char *old_r2 = getenv("SKYRIM_ROOT");
        if (old_r2) snprintf(prev_root2, sizeof(prev_root2), "%s", old_r2);
        setenv("SKYRIM_ROOT", st2_root, 1);

        call_papyrus(&cpu, "JsonUtil", "ResetAll", 0, 0, NULL, res);
        call_papyrus(&cpu, "JsonUtil", "SetIntValue", 0, 3,
                     (uint32_t[3]){ make_vm_val_str("unit_test"), make_vm_val_str("hp"), make_vm_val_int(250) }, res);
        call_papyrus(&cpu, "JsonUtil", "SetPathStringValue", 0, 3,
                     (uint32_t[3]){ make_vm_val_str("unit_test"), make_vm_val_str(".meta.author"), make_vm_val_str("skygame") }, res);
        call_papyrus(&cpu, "JsonUtil", "SetFormValue", 0, 3,
                     (uint32_t[3]){ make_vm_val_str("unit_test"), make_vm_val_str("actor"), player_val }, res);
        call_papyrus(&cpu, "JsonUtil", "Save", 0, 2,
                     (uint32_t[2]){ make_vm_val_str("unit_test"), make_vm_val_bool(0) }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "JsonUtil", "Unload", 0, 3,
                     (uint32_t[3]){ make_vm_val_str("unit_test"), make_vm_val_bool(0), make_vm_val_bool(0) }, res);
        call_papyrus(&cpu, "JsonUtil", "Load", 0, 1,
                     (uint32_t[1]){ make_vm_val_str("unit_test") }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "JsonUtil", "GetPathStringValue", 0, 3,
                     (uint32_t[3]){ make_vm_val_str("unit_test"), make_vm_val_str(".meta.author"), make_vm_val_str("") }, res);
        assert(strcmp(GSTR(G32(res + 4u)), "skygame") == 0);
        call_papyrus(&cpu, "JsonUtil", "GetFormValue", 0, 3,
                     (uint32_t[3]){ make_vm_val_str("unit_test"), make_vm_val_str("actor"), none_form_val }, res);
        assert(G32(res + 4u) != 0u);
        call_papyrus(&cpu, "JsonUtil", "JsonInFolder", 0, 1, (uint32_t[1]){ make_vm_val_str("") }, res);
        assert(G32(G32(res + 4u) + 0x08u) >= 1u);

        call_papyrus(&cpu, "MiscUtil", "WriteToFile", 0, 4,
                     (uint32_t[4]){ make_vm_val_str("misc_unit.txt"), make_vm_val_str("line1"), make_vm_val_bool(0), make_vm_val_bool(0) }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "MiscUtil", "FileExists", 0, 1, (uint32_t[1]){ make_vm_val_str("misc_unit.txt") }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "MiscUtil", "ReadFromFile", 0, 1, (uint32_t[1]){ make_vm_val_str("misc_unit.txt") }, res);
        assert(strcmp(GSTR(G32(res + 4u)), "line1") == 0);

        /* 6. JContainers: JMap, JArray, JIntMap, JFormMap, JValue, JDB, JFormDB, JString */
        call_papyrus(&cpu, "JContainers", "APIVersion", 0, 0, NULL, res);
        assert((int32_t)G32(res + 4u) == 3);
        call_papyrus(&cpu, "JContainers", "isInstalled", 0, 0, NULL, res);
        assert(G32(res + 4u) == 1u);

        call_papyrus(&cpu, "JMap", "object", 0, 0, NULL, res);
        int32_t jmap_id = (int32_t)G32(res + 4u);
        assert(jmap_id > 0);
        call_papyrus(&cpu, "JValue", "retain", 0, 2, (uint32_t[2]){ make_vm_val_int(jmap_id), make_vm_val_str("unit") }, res);
        call_papyrus(&cpu, "JMap", "setInt", 0, 3, (uint32_t[3]){ make_vm_val_int(jmap_id), make_vm_val_str("hp"), make_vm_val_int(99) }, res);

        call_papyrus(&cpu, "JArray", "object", 0, 0, NULL, res);
        int32_t jarr_id = (int32_t)G32(res + 4u);
        call_papyrus(&cpu, "JArray", "addInt", 0, 3, (uint32_t[3]){ make_vm_val_int(jarr_id), make_vm_val_int(5), make_vm_val_int(-1) }, res);
        call_papyrus(&cpu, "JArray", "addInt", 0, 3, (uint32_t[3]){ make_vm_val_int(jarr_id), make_vm_val_int(15), make_vm_val_int(-1) }, res);
        call_papyrus(&cpu, "JValue", "solveObjSetter", 0, 4,
                     (uint32_t[4]){ make_vm_val_int(jmap_id), make_vm_val_str(".stats.nums"), make_vm_val_int(jarr_id), make_vm_val_bool(1) }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "JValue", "solveInt", 0, 3,
                     (uint32_t[3]){ make_vm_val_int(jmap_id), make_vm_val_str(".stats.nums@maxNum"), make_vm_val_int(0) }, res);
        assert((int32_t)G32(res + 4u) == 15);
        call_papyrus(&cpu, "JValue", "solveInt", 0, 3,
                     (uint32_t[3]){ make_vm_val_int(jmap_id), make_vm_val_str(".stats.nums@sum"), make_vm_val_int(0) }, res);
        assert((int32_t)G32(res + 4u) == 20);
        call_papyrus(&cpu, "JValue", "writeToFile", 0, 2,
                     (uint32_t[2]){ make_vm_val_int(jmap_id), make_vm_val_str("jc_unit.json") }, res);
        call_papyrus(&cpu, "JValue", "readFromFile", 0, 1,
                     (uint32_t[1]){ make_vm_val_str("jc_unit.json") }, res);
        int32_t jmap_reloaded = (int32_t)G32(res + 4u);
        assert(jmap_reloaded > 0);
        call_papyrus(&cpu, "JValue", "solveInt", 0, 3,
                     (uint32_t[3]){ make_vm_val_int(jmap_reloaded), make_vm_val_str(".hp"), make_vm_val_int(0) }, res);
        assert((int32_t)G32(res + 4u) == 99);

        call_papyrus(&cpu, "JDB", "solveStrSetter", 0, 3,
                     (uint32_t[3]){ make_vm_val_str(".unit.name"), make_vm_val_str("cosave_ok"), make_vm_val_bool(1) }, res);
        assert(G32(res + 4u) == 1u);
        call_papyrus(&cpu, "JFormDB", "setInt", 0, 3,
                     (uint32_t[3]){ player_val, make_vm_val_str(".uform.level"), make_vm_val_int(55) }, res);
        call_papyrus(&cpu, "JFormDB", "getInt", 0, 2,
                     (uint32_t[2]){ player_val, make_vm_val_str(".uform.level") }, res);
        assert((int32_t)G32(res + 4u) == 55);
        call_papyrus(&cpu, "JString", "encodeFormToString", 0, 1, (uint32_t[1]){ player_val }, res);
        assert(strstr(GSTR(G32(res + 4u)), "__formData|Skyrim.esm|") != NULL);

        /* 7. Cosave sidecar round-trip (save -> full plugin reset -> load -> verify restored state) */
        char ess_path[256];
        snprintf(ess_path, sizeof(ess_path), "%s/UserDocuments/My Games/Skyrim/Saves/unit.ess", st2_root);
        skse_cosave_notify_save(ess_path);
        char sc_path[320];
        assert(skse_cosave_sidecar_path(ess_path, sc_path, sizeof(sc_path)) == 0);
        assert(access(sc_path, F_OK) == 0);

        /* Mutate/wipe in-memory values, then reload from sidecar */
        call_papyrus(&cpu, "StorageUtil", "ClearAll", 0, 0, NULL, res);
        skse_cosave_notify_load(ess_path);
        call_papyrus(&cpu, "StorageUtil", "GetIntValue", 0, 3,
                     (uint32_t[3]){ none_form_val, make_vm_val_str("su.k"), make_vm_val_int(0) }, res);
        assert((int32_t)G32(res + 4u) == 123);
        call_papyrus(&cpu, "JDB", "solveStr", 0, 2,
                     (uint32_t[2]){ make_vm_val_str(".unit.name"), make_vm_val_str("") }, res);
        assert(strcmp(GSTR(G32(res + 4u)), "cosave_ok") == 0);
        call_papyrus(&cpu, "JValue", "solveInt", 0, 3,
                     (uint32_t[3]){ make_vm_val_int(jmap_id), make_vm_val_str(".stats.nums@maxNum"), make_vm_val_int(0) }, res);
        assert((int32_t)G32(res + 4u) == 15);
        call_papyrus(&cpu, "JValue", "release", 0, 1, (uint32_t[1]){ make_vm_val_int(jmap_id) }, res);
        assert(G32(res + 4u) == 0u);

        if (prev_root2[0]) setenv("SKYRIM_ROOT", prev_root2, 1); else unsetenv("SKYRIM_ROOT");
        {
            char rm_cmd[320];
            snprintf(rm_cmd, sizeof(rm_cmd), "rm -rf '%s'", st2_root);
            if (system(rm_cmd) != 0) assert(0);
        }
    }

    /* papyrus_error hook */
    uint32_t err_sp = 0x01F00000u - 16u;
    P32(err_sp + 4u, skse_guest_cstr("Unbound native function \"Foo\" called"));
    SETREG(&cpu, R_ESP, err_sp);
    skse_hook_papyrus_error(&cpu);
    SETREG(&cpu, R_ESP, saved_esp);

    printf("skse_test: ALL CHECKS PASSED\n");
    free(MEM);
    return 0;
}
