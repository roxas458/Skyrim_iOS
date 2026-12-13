#pragma once
#include <stdbool.h>
#include <stddef.h>

// Exact leaf paths only. Names must leave space for the host's JSON co-save.
bool fnv_save_name(const char *name);

// Lightweight LE signature, header and thumbnail bounds check. Does not
// guarantee that the payload can be loaded by the game or a particular mod.
bool fnv_save_data(const void *data, size_t size);
bool fnv_save_file(const char *path);

// Copy a save into an existing directory. Never replace a slot or inherit an
// orphaned companion. Returns 0 on success or an errno value on failure.
int fnv_save_copy(const char *directory, const char *name, const char *ess,
                  const char *skse, const char *plugins_json);
