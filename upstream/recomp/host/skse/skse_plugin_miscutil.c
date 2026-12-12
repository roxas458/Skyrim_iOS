#include "skse_plugins.h"
#include "skse_papyrus.h"
#include "skse_papyrus_internal.h"
#include "skse_json.h"
#include "skse_guest.h"
#include "mod_vfs.h"
#include <dirent.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <time.h>

static int g_mu_free_cam = 0;
static int g_mu_menus_enabled = 1;

void skse_plugin_miscutil_reset(void) {
    g_mu_free_cam = 0;
    g_mu_menus_enabled = 1;
}

static char *mu_strdup(const char *s) {
    if (!s) s = "";
    size_t n = strlen(s);
    char *p = (char *)malloc(n + 1u);
    if (p) memcpy(p, s, n + 1u);
    return p;
}

// Resolve a relative MiscUtil file/folder path safely against SKYRIM_ROOT (for Data/...) or
// UserDocuments. Reading tries UserDocuments -> game_root -> VFS Data/.
static int mu_build_host_paths(const char *rel_in, char *game_p, size_t gp_sz,
                               char *docs_p, size_t dp_sz, char *vfs_p, size_t vp_sz) {
    char rel[512];
    if (skse_sanitize_rel_path(rel_in, rel, sizeof(rel)) != 0) return -1;
    const char *root = skse_host_game_root();
    char docs[768];
    skse_host_user_docs_dir(docs, sizeof(docs));

    if (game_p) snprintf(game_p, gp_sz, "%s/%s", root, rel);
    if (docs_p) snprintf(docs_p, dp_sz, "%s/%s", docs, rel);
    if (vfs_p) {
        const char *sub = rel;
        if (strncasecmp(rel, "Data/", 5) == 0) sub = rel + 5;
        snprintf(vfs_p, vp_sz, "%s", sub);
    }
    return 0;
}

static int mu_pick_read_path(const char *rel_in, char *out, size_t out_sz) {
    char gp[1400], dp[1400], vp[512];
    if (mu_build_host_paths(rel_in, gp, sizeof(gp), dp, sizeof(dp), vp, sizeof(vp)) != 0) return 0;
    struct stat st;
    if (stat(dp, &st) == 0) { snprintf(out, out_sz, "%s", dp); return 1; }
    if (stat(gp, &st) == 0) { snprintf(out, out_sz, "%s", gp); return 1; }
    if (mod_vfs_is_active() && mod_vfs_resolve(vp, out, out_sz, NULL)) {
        if (stat(out, &st) == 0) return 1;
    }
    return 0;
}

static void fn_MU_FileExists(PapyrusCtx *ctx) {
    char out[1400];
    int exists = mu_pick_read_path(skse_ctx_str(ctx, 0), out, sizeof(out));
    if (exists) {
        struct stat st;
        exists = (stat(out, &st) == 0 && S_ISREG(st.st_mode));
    }
    skse_ctx_ret_bool(ctx, exists);
}

static void mu_list_dir(PapyrusCtx *ctx, int want_dirs) {
    const char *dir_in = skse_ctx_str(ctx, 0);
    const char *ext = want_dirs ? "" : skse_ctx_str(ctx, 1);
    char rel[512];
    if (!dir_in || !dir_in[0]) {
        rel[0] = '\0';
    } else if (skse_sanitize_rel_path(dir_in, rel, sizeof(rel)) != 0) {
        skse_ctx_ret_str_arr(ctx, NULL, 0u);
        return;
    }

    const char *root = skse_host_game_root();
    char docs[768], candidates[2][1400];
    skse_host_user_docs_dir(docs, sizeof(docs));
    if (rel[0]) {
        snprintf(candidates[0], sizeof(candidates[0]), "%s/%s", docs, rel);
        snprintf(candidates[1], sizeof(candidates[1]), "%s/%s", root, rel);
    } else {
        snprintf(candidates[0], sizeof(candidates[0]), "%s", docs);
        snprintf(candidates[1], sizeof(candidates[1]), "%s", root);
    }

    size_t elen = ext ? strlen(ext) : 0u;
    size_t cap = 32u, n = 0u;
    char **out = (char **)malloc(cap * sizeof(char *));
    for (int c = 0; c < 2 && out; c++) {
        DIR *dp = opendir(candidates[c]);
        if (!dp) continue;
        struct dirent *de;
        while ((de = readdir(dp)) != NULL) {
            if (de->d_name[0] == '.') continue;
            char full[1600];
            int written = snprintf(full, sizeof(full), "%s/%s", candidates[c], de->d_name);
            if (written < 0 || (size_t)written >= sizeof(full)) continue;
            struct stat st;
            if (stat(full, &st) != 0) continue;
            if (want_dirs ? !S_ISDIR(st.st_mode) : !S_ISREG(st.st_mode)) continue;
            if (!want_dirs && elen > 0u) {
                size_t nl = strlen(de->d_name);
                if (nl < elen || strcasecmp(de->d_name + nl - elen, ext) != 0) continue;
            }
            int dup = 0;
            for (size_t j = 0u; j < n && !dup; j++) dup = (strcasecmp(out[j], de->d_name) == 0);
            if (dup) continue;
            if (n == cap) {
                cap *= 2u;
                char **np = (char **)realloc(out, cap * sizeof(char *));
                if (!np) break;
                out = np;
            }
            out[n++] = mu_strdup(de->d_name);
        }
        closedir(dp);
    }

    skse_ctx_ret_str_arr(ctx, (const char *const *)out, (uint32_t)n);
    for (size_t i = 0u; i < n; i++) free(out[i]);
    free(out);
}

static void fn_MU_FilesInFolder(PapyrusCtx *ctx)   { mu_list_dir(ctx, 0); }
static void fn_MU_FoldersInFolder(PapyrusCtx *ctx) { mu_list_dir(ctx, 1); }

static void fn_MU_ReadFromFile(PapyrusCtx *ctx) {
    char p[1400];
    if (!mu_pick_read_path(skse_ctx_str(ctx, 0), p, sizeof(p))) {
        skse_ctx_ret_str(ctx, "");
        return;
    }
    char *txt = skse_host_read_file_text(p, NULL);
    skse_ctx_ret_str(ctx, txt ? txt : "");
    free(txt);
}

static void fn_MU_WriteToFile(PapyrusCtx *ctx) {
    const char *fn = skse_ctx_str(ctx, 0);
    const char *text = skse_ctx_str(ctx, 1);
    int append = skse_ctx_bool(ctx, 2, 1);
    int timestamp = skse_ctx_bool(ctx, 3, 0);
    char gp[1400], dp[1400];
    if (mu_build_host_paths(fn, gp, sizeof(gp), dp, sizeof(dp), NULL, 0u) != 0) {
        skse_ctx_ret_bool(ctx, 0);
        return;
    }
    // Route relative writes under Data/... vs UserDocuments/... cleanly:
    // keep writes outside Data/ in UserDocuments, or under SKYRIM_ROOT if explicitly Data/...
    char rel[512];
    skse_sanitize_rel_path(fn, rel, sizeof(rel));
    const char *target = (strncasecmp(rel, "Data/", 5) == 0) ? gp : dp;
    if (skse_host_mkdir_parent(target) != 0) {
        skse_ctx_ret_bool(ctx, 0);
        return;
    }
    FILE *fp = fopen(target, append ? "ab" : "wb");
    if (!fp) { skse_ctx_ret_bool(ctx, 0); return; }
    if (timestamp) {
        time_t now = time(NULL);
        struct tm tm_now;
        localtime_r(&now, &tm_now);
        char ts[64];
        strftime(ts, sizeof(ts), "[%Y-%m-%d %H:%M:%S] ", &tm_now);
        fputs(ts, fp);
    }
    if (text && text[0]) fputs(text, fp);
    if (append) fputc('\n', fp);
    fclose(fp);
    skse_ctx_ret_bool(ctx, 1);
}

static void fn_MU_PrintConsole(PapyrusCtx *ctx) {
    skse_console_print(ctx->c, skse_ctx_str(ctx, 0));
}

static void fn_MU_SetFreeCameraState(PapyrusCtx *ctx) {
    int enable = skse_ctx_bool(ctx, 0, 1);
    float speed = skse_ctx_float(ctx, 1, 10.0f);
    if (enable != g_mu_free_cam) {
        g_mu_free_cam = enable;
        skse_console_execute(ctx->c, "tfc");
    }
    if (enable && speed > 0.0f) {
        char cmd[64];
        snprintf(cmd, sizeof(cmd), "sucsm %.3f", speed);
        skse_console_execute(ctx->c, cmd);
    }
}

static void fn_MU_ToggleFreeCamera(PapyrusCtx *ctx) {
    int stop_time = skse_ctx_bool(ctx, 0, 0);
    g_mu_free_cam = !g_mu_free_cam;
    skse_console_execute(ctx->c, stop_time ? "tfc 1" : "tfc");
}

static void fn_MU_SetFreeCameraSpeed(PapyrusCtx *ctx) {
    float speed = skse_ctx_float(ctx, 0, 10.0f);
    if (speed > 0.0f) {
        char cmd[64];
        snprintf(cmd, sizeof(cmd), "sucsm %.3f", speed);
        skse_console_execute(ctx->c, cmd);
    }
}

static void fn_MU_SetMenus(PapyrusCtx *ctx) {
    int enabled = skse_ctx_bool(ctx, 0, 1);
    if (enabled != g_mu_menus_enabled) {
        g_mu_menus_enabled = enabled;
        skse_console_execute(ctx->c, "tm");
    }
}

// ---- Race & Cell Scanning (Verified TESV.exe 1.9.32.0.8 Offsets) --------------------------------

static const char *race_editor_id_of(uint32_t race_ptr) {
    if (!skse_valid_ptr(race_ptr) || MEM[race_ptr + 0x12u] != 0x0Eu) return "";
    uint32_t ed_va = G32(race_ptr + 0x1D0u); // verified in skse_papyrus_forms.c:73
    return skse_valid_ptr(ed_va) ? GSTR(ed_va) : "";
}

static void fn_MU_GetRaceEditorID(PapyrusCtx *ctx) {
    skse_ctx_ret_str(ctx, race_editor_id_of(skse_ctx_form(ctx, 0)));
}

static void fn_MU_GetActorRaceEditorID(PapyrusCtx *ctx) {
    uint32_t actor = skse_ctx_form(ctx, 0);
    if (!skse_valid_ptr(actor)) { skse_ctx_ret_str(ctx, ""); return; }
    uint32_t base = G32(actor + 0x24u);
    if (!skse_valid_ptr(base) || MEM[base + 0x12u] != 0x2Bu) { skse_ctx_ret_str(ctx, ""); return; }
    uint32_t race = G32(base + 0xC4u); // TESRaceForm inside TESNPC (+0xC0 + 4)
    skse_ctx_ret_str(ctx, race_editor_id_of(race));
}

static int kwf_has_keyword(CPU *c, uint32_t form, uint32_t kw) {
    if (!kw || !skse_valid_ptr(form)) return 0;
    uint32_t kwf = skse_call_cdecl(c, TESV_FORM_TO_KEYWORDFORM, 1, &form);
    if (!skse_valid_ptr(kwf)) return 0;
    uint32_t arr = G32(kwf + 4u);
    uint32_t cnt = G32(kwf + 8u);
    if (!skse_valid_ptr(arr) || cnt > 4096u) return 0;
    for (uint32_t i = 0u; i < cnt; i++) {
        if (G32(arr + i * 4u) == kw) return 1;
    }
    return 0;
}

static int ref_has_keyword(CPU *c, uint32_t ref, uint32_t kw) {
    if (!kw) return 1;
    if (kwf_has_keyword(c, ref, kw)) return 1;
    uint32_t base = G32(ref + 0x24u);
    if (skse_valid_ptr(base)) {
        if (kwf_has_keyword(c, base, kw)) return 1;
        if (MEM[base + 0x12u] == 0x2Bu) {
            uint32_t race = G32(base + 0xC4u);
            if (skse_valid_ptr(race) && kwf_has_keyword(c, race, kw)) return 1;
        }
    }
    return 0;
}

static float ref_dist_3d(uint32_t a, uint32_t b) {
    float ax = 0.0f, ay = 0.0f, az = 0.0f;
    float bx = 0.0f, by = 0.0f, bz = 0.0f;
    uint32_t bits;
    bits = G32(a + 0x34u); memcpy(&ax, &bits, 4);
    bits = G32(a + 0x38u); memcpy(&ay, &bits, 4);
    bits = G32(a + 0x3Cu); memcpy(&az, &bits, 4);
    bits = G32(b + 0x34u); memcpy(&bx, &bits, 4);
    bits = G32(b + 0x38u); memcpy(&by, &bits, 4);
    bits = G32(b + 0x3Cu); memcpy(&bz, &bits, 4);
    float dx = ax - bx, dy = ay - by, dz = az - bz;
    return sqrtf(dx * dx + dy * dy + dz * dz);
}

static int actor_is_dead_fast(CPU *c, uint32_t actor) {
    if (!skse_valid_ptr(actor) || MEM[actor + 0x12u] != 0x3Eu) return 1;
    // Verified ActorValueOwner subobject at Actor+0x60, vtable +0x04 GetCurrentAV(24 = Health)
    uint32_t vtbl = G32(actor + 0x60u);
    if (!skse_valid_ptr(vtbl)) return 0;
    uint32_t av_health = 24u;
    double hp = 1.0;
    skse_call_vtable_st0(c, actor + 0x60u, 0x04u, 1, &av_health, &hp);
    return isfinite(hp) && hp <= 0.0;
}

static int32_t actor_faction_rank_scan(CPU *c, uint32_t actor, uint32_t faction, int *in_faction) {
    *in_faction = 0;
    if (!skse_valid_ptr(actor) || !skse_valid_ptr(faction)) return -1;
    // Check BaseExtraList (+0x48) -> ExtraFactionChanges (0x5B) via verified 0x0040A8A0
    uint32_t type5b = 0x5Bu;
    uint32_t ex = skse_call_thiscall(c, 0x0040A8A0u, actor + 0x48u, 1, &type5b);
    if (skse_valid_ptr(ex)) {
        uint32_t entries = G32(ex + 0x0Cu);
        uint32_t count = G32(ex + 0x14u);
        if (skse_valid_ptr(entries) && count <= 256u) {
            for (uint32_t i = 0u; i < count; i++) {
                if (G32(entries + i * 8u) == faction) {
                    *in_faction = 1;
                    return (int32_t)(int8_t)MEM[entries + i * 8u + 4u];
                }
            }
        }
    }
    uint32_t base = G32(actor + 0x24u);
    if (skse_valid_ptr(base) && MEM[base + 0x12u] == 0x2Bu) {
        uint32_t entries = G32(base + 0x4Cu);
        uint32_t count = G32(base + 0x54u);
        if (skse_valid_ptr(entries) && count <= 256u) {
            for (uint32_t i = 0u; i < count; i++) {
                if (G32(entries + i * 8u) == faction) {
                    *in_faction = 1;
                    return (int32_t)(int8_t)MEM[entries + i * 8u + 4u];
                }
            }
        }
    }
    return -1;
}

static void fn_MU_ScanCellNPCs(PapyrusCtx *ctx) {
    uint32_t center = skse_ctx_form(ctx, 0);
    float radius = skse_ctx_float(ctx, 1, 5000.0f);
    uint32_t kw = skse_ctx_form(ctx, 2);
    int ignore_dead = skse_ctx_bool(ctx, 3, 1);

    uint32_t cell = skse_valid_ptr(center) ? G32(center + 0x40u) : 0u;
    uint32_t entries = skse_valid_ptr(cell) ? G32(cell + 0x4Cu) : 0u;
    uint32_t total = skse_valid_ptr(cell) ? G32(cell + 0x54u) : 0u;
    if (!skse_valid_ptr(entries) || total > 65536u) {
        skse_ctx_ret_form_arr(ctx, 0x3Eu, NULL, 0u);
        return;
    }

    uint32_t out[512];
    uint32_t n = 0u;
    for (uint32_t i = 0u; i < total && n < 512u; i++) {
        uint32_t ref = G32(entries + i * 4u);
        if (!skse_valid_ptr(ref) || MEM[ref + 0x12u] != 0x3Eu) continue;
        if (radius > 0.0f && ref_dist_3d(center, ref) > radius) continue;
        if (ignore_dead && actor_is_dead_fast(ctx->c, ref)) continue;
        if (kw && !ref_has_keyword(ctx->c, ref, kw)) continue;
        out[n++] = ref;
    }
    skse_ctx_ret_form_arr(ctx, 0x3Eu, out, n);
}

static void fn_MU_ScanCellNPCsByFaction(PapyrusCtx *ctx) {
    uint32_t faction = skse_ctx_form(ctx, 0);
    uint32_t center = skse_ctx_form(ctx, 1);
    float radius = skse_ctx_float(ctx, 2, 5000.0f);
    int32_t min_rank = skse_ctx_int(ctx, 3, 0);
    int32_t max_rank = skse_ctx_int(ctx, 4, 127);
    int ignore_dead = skse_ctx_bool(ctx, 5, 1);

    uint32_t cell = skse_valid_ptr(center) ? G32(center + 0x40u) : 0u;
    uint32_t entries = skse_valid_ptr(cell) ? G32(cell + 0x4Cu) : 0u;
    uint32_t total = skse_valid_ptr(cell) ? G32(cell + 0x54u) : 0u;
    if (!skse_valid_ptr(faction) || !skse_valid_ptr(entries) || total > 65536u) {
        skse_ctx_ret_form_arr(ctx, 0x3Eu, NULL, 0u);
        return;
    }

    uint32_t out[512];
    uint32_t n = 0u;
    for (uint32_t i = 0u; i < total && n < 512u; i++) {
        uint32_t ref = G32(entries + i * 4u);
        if (!skse_valid_ptr(ref) || MEM[ref + 0x12u] != 0x3Eu) continue;
        if (radius > 0.0f && ref_dist_3d(center, ref) > radius) continue;
        if (ignore_dead && actor_is_dead_fast(ctx->c, ref)) continue;
        int in_fac = 0;
        int32_t rank = actor_faction_rank_scan(ctx->c, ref, faction, &in_fac);
        if (!in_fac || rank < min_rank || rank > max_rank) continue;
        out[n++] = ref;
    }
    skse_ctx_ret_form_arr(ctx, 0x3Eu, out, n);
}

static void fn_MU_ScanCellObjects(PapyrusCtx *ctx) {
    int32_t form_type = skse_ctx_int(ctx, 0, 0);
    uint32_t center = skse_ctx_form(ctx, 1);
    float radius = skse_ctx_float(ctx, 2, 5000.0f);
    uint32_t kw = skse_ctx_form(ctx, 3);

    uint32_t cell = skse_valid_ptr(center) ? G32(center + 0x40u) : 0u;
    uint32_t entries = skse_valid_ptr(cell) ? G32(cell + 0x4Cu) : 0u;
    uint32_t total = skse_valid_ptr(cell) ? G32(cell + 0x54u) : 0u;
    if (!skse_valid_ptr(entries) || total > 65536u) {
        skse_ctx_ret_form_arr(ctx, 0x3Du, NULL, 0u);
        return;
    }

    uint32_t out[512];
    uint32_t n = 0u;
    for (uint32_t i = 0u; i < total && n < 512u; i++) {
        uint32_t ref = G32(entries + i * 4u);
        if (!skse_valid_ptr(ref)) continue;
        if (form_type != 0) {
            uint32_t base = G32(ref + 0x24u);
            if (!skse_valid_ptr(base) || MEM[base + 0x12u] != (uint8_t)form_type) continue;
        }
        if (radius > 0.0f && ref_dist_3d(center, ref) > radius) continue;
        if (kw && !ref_has_keyword(ctx->c, ref, kw)) continue;
        out[n++] = ref;
    }
    skse_ctx_ret_form_arr(ctx, 0x3Du, out, n);
}

static void fn_MU_GetNodeRotation(PapyrusCtx *ctx) { skse_ctx_ret_float(ctx, 0.0f); }
static void fn_MU_SetNodeRotation(PapyrusCtx *ctx) { (void)ctx; }

// ---- Registration -------------------------------------------------------------------------------

void skse_register_plugin_miscutil(CPU *c, uint32_t reg) {
    static const uint32_t a_s[]     = { SKSE_VM_STRING };
    static const uint32_t a_ss[]    = { SKSE_VM_STRING, SKSE_VM_STRING };
    static const uint32_t a_ssbb[]  = { SKSE_VM_STRING, SKSE_VM_STRING, SKSE_VM_BOOL, SKSE_VM_BOOL };
    static const uint32_t a_bf[]    = { SKSE_VM_BOOL, SKSE_VM_FLOAT };
    static const uint32_t a_b[]     = { SKSE_VM_BOOL };
    static const uint32_t a_f[]     = { SKSE_VM_FLOAT };
    static const uint32_t a_race[]  = { SKSE_TYPE_TYPED_MARKER(0x0Eu) };
    static const uint32_t a_actor[] = { SKSE_TYPE_TYPED_MARKER(0x3Eu) };
    static const uint32_t a_scnpc[] = { SKSE_TYPE_TYPED_MARKER(0x3Du), SKSE_VM_FLOAT, SKSE_TYPE_TYPED_MARKER(0x04u), SKSE_VM_BOOL };
    static const uint32_t a_scfac[] = { SKSE_TYPE_TYPED_MARKER(0x0Bu), SKSE_TYPE_TYPED_MARKER(0x3Du), SKSE_VM_FLOAT, SKSE_VM_INT, SKSE_VM_INT, SKSE_VM_BOOL };
    static const uint32_t a_scobj[] = { SKSE_VM_INT, SKSE_TYPE_TYPED_MARKER(0x3Du), SKSE_VM_FLOAT, SKSE_TYPE_TYPED_MARKER(0x04u) };
    static const uint32_t a_gnr[]   = { SKSE_TYPE_TYPED_MARKER(0x3Du), SKSE_VM_STRING, SKSE_VM_BOOL, SKSE_VM_INT };
    static const uint32_t a_snr[]   = { SKSE_TYPE_TYPED_MARKER(0x3Du), SKSE_VM_STRING, SKSE_VM_BOOL, SKSE_VM_FLOAT, SKSE_VM_INT };

    skse_reg_papyrus_fn(c, reg, "MiscUtil", "FileExists",            1, SKSE_VM_BOOL,                    1, a_s,     fn_MU_FileExists);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "FilesInFolder",         1, SKSE_VM_STRING_ARR,              2, a_ss,    fn_MU_FilesInFolder);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "FoldersInFolder",       1, SKSE_VM_STRING_ARR,              1, a_s,     fn_MU_FoldersInFolder);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "ReadFromFile",          1, SKSE_VM_STRING,                  1, a_s,     fn_MU_ReadFromFile);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "WriteToFile",           1, SKSE_VM_BOOL,                    4, a_ssbb,  fn_MU_WriteToFile);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "PrintConsole",          1, SKSE_VM_NONE,                    1, a_s,     fn_MU_PrintConsole);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "SetFreeCameraState",    1, SKSE_VM_NONE,                    2, a_bf,    fn_MU_SetFreeCameraState);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "ToggleFreeCamera",      1, SKSE_VM_NONE,                    1, a_b,     fn_MU_ToggleFreeCamera);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "SetFreeCameraSpeed",    1, SKSE_VM_NONE,                    1, a_f,     fn_MU_SetFreeCameraSpeed);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "SetMenus",              1, SKSE_VM_NONE,                    1, a_b,     fn_MU_SetMenus);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "GetRaceEditorID",       1, SKSE_VM_STRING,                  1, a_race,  fn_MU_GetRaceEditorID);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "GetActorRaceEditorID",  1, SKSE_VM_STRING,                  1, a_actor, fn_MU_GetActorRaceEditorID);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "ScanCellNPCs",          1, SKSE_TYPE_TYPED_ARR_MARKER(0x3E),4, a_scnpc, fn_MU_ScanCellNPCs);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "ScanCellNPCsByFaction", 1, SKSE_TYPE_TYPED_ARR_MARKER(0x3E),6, a_scfac, fn_MU_ScanCellNPCsByFaction);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "ScanCellObjects",       1, SKSE_TYPE_TYPED_ARR_MARKER(0x3D),4, a_scobj, fn_MU_ScanCellObjects);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "GetNodeRotation",       1, SKSE_VM_FLOAT,                   4, a_gnr,   fn_MU_GetNodeRotation);
    skse_reg_papyrus_fn(c, reg, "MiscUtil", "SetNodeRotation",       1, SKSE_VM_NONE,                    5, a_snr,   fn_MU_SetNodeRotation);
}
