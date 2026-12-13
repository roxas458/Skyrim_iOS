#pragma once
#include <stddef.h>
#include <time.h>

// Non-destructive Mod Organizer 2-style Virtual File System for SKYgame.
//
// Each mod lives isolated under <game_root>/Mods/mods/<folder>/ so the vanilla
// <game_root>/Data directory stays untouched. Before starting the guest,
// mod_vfs_configure() indexes all enabled mods (ordered lowest -> highest
// priority) on top of vanilla Data/. All Win32 path lookups inside Data/
// (CreateFileA/W, GetFileAttributes*, FindFirstFileA/FindNextFileA) resolve
// through these immutable tables in O(1), with synthetic ascending mtimes
// assigned to active plugins so Skyrim LE honors the configured load order.

typedef struct {
    const char *name;
    const char *real_path;
    int is_dir;
    time_t virtual_mtime;
} ModVFSDirEntry;

void mod_vfs_reset(void);
int mod_vfs_is_active(void);

// mod_dirs are ordered lowest-to-highest priority (mod_dirs[mod_count - 1] wins conflicts).
// An incomplete index fails the mount and leaves the overlay inactive.
// Returns 1 on success, 0 on error. Calling with mod_count == 0 activates pass-through (inactive).
int mod_vfs_configure(const char *game_root, const char *const *mod_dirs, size_t mod_count);

// Assigns synthetic ascending virtual mtimes to active .esm/.esp plugins (both in file_map and
// root Data/ dir entries) so Skyrim loads plugins in exact configured load order.
void mod_vfs_set_plugin_order(const char *const *plugin_names, size_t plugin_count);

// Extracts the Data-relative path if `path` points to <game_root>/Data, Data/, or ./Data/.
// Normalizes '\' -> '/', strips trailing slashes. Returns 1 if inside Data/ (rel_out = "" for Data itself),
// or 0 otherwise, including when a buffer is too small.
int mod_vfs_extract_data_rel(const char *path, char *rel_out, size_t rel_cap);

// Looks up `rel_path` (Data-relative, case-insensitive) in the merged VFS.
// Returns 1 if found (copying winning host path to out_path and virtual_mtime if non-NULL),
// or 0 if not present in VFS or out_path cannot hold the full result.
int mod_vfs_resolve(const char *rel_path, char *out_path, size_t out_cap, time_t *out_virtual_mtime);

// Returns the merged, deduplicated child entries for Data-relative directory `rel_dir`
// ("" for Data/ root). Returns NULL if `rel_dir` is not a VFS directory.
const ModVFSDirEntry *mod_vfs_dir_entries(const char *rel_dir, size_t *out_count);
