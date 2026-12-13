// Exercise the real read-only overlay, including a failed allocation at
// each step of the initial index build. No game files or Apple SDK needed.
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static size_t allocation, fail_at;
#define malloc(n) (++allocation == fail_at ? NULL : malloc(n))
#define calloc(n,sz) (++allocation == fail_at ? NULL : calloc((n),(sz)))
#define realloc(p,n) (++allocation == fail_at ? NULL : realloc((p),(n)))
#define strdup(s) (++allocation == fail_at ? NULL : strdup(s))
#include "mod_vfs.c"
#undef malloc
#undef calloc
#undef realloc
#undef strdup

static void check_order(const char *name, time_t expected) {
    char path[1024];
    time_t mt = -1;
    assert(mod_vfs_resolve(name, path, sizeof(path), &mt));
    assert(mt == expected);
    size_t count = 0;
    const ModVFSDirEntry *entries = mod_vfs_dir_entries("", &count);
    size_t found = 0;
    for (size_t i = 0; i < count; ++i) {
        if (strcasecmp(name, entries[i].name) == 0) {
            assert(entries[i].virtual_mtime == expected);
            found++;
        }
    }
    assert(found == 1);
}

int main(void) {
    const char *mods[] = {"first", "second"};
    assert(mod_vfs_configure("root", mods, 2));
    size_t allocations = allocation;
    assert(allocations > 10);
    char path[1024];
    assert(mod_vfs_extract_data_rel("./Data\\Textures//a.dds", path, sizeof(path)));
    assert(strcmp(path, "Textures/a.dds") == 0);
    assert(mod_vfs_resolve("textures\\A.dds", path, sizeof(path), NULL));
    assert(strcmp(path, "second/textures/A.dds") == 0);
    assert(mod_vfs_resolve("untouched.txt", path, sizeof(path), NULL));
    assert(strcmp(path, "root/dAtA/untouched.txt") == 0 ||
           strcmp(path, "root/Data/untouched.txt") == 0);
    assert(!mod_vfs_resolve("cycle/cycle", path, sizeof(path), NULL));
    assert(!mod_vfs_resolve("linked", path, sizeof(path), NULL));
    assert(!mod_vfs_resolve("fomod/ModuleConfig.xml", path, sizeof(path), NULL));
    char small[3] = "ok";
    assert(!mod_vfs_extract_data_rel("Data/foo", small, sizeof(small)));
    assert(!mod_vfs_resolve("textures/a.dds", small, sizeof(small), NULL));
    assert(!mod_vfs_resolve("textures", small, sizeof(small), NULL));
    assert(strcmp(small, "ok") == 0);
    char long_path[1200];
    memset(long_path, 'a', sizeof(long_path) - 1);
    memcpy(long_path, "Data/", 5);
    long_path[sizeof(long_path) - 1] = 0;
    assert(!mod_vfs_extract_data_rel(long_path, path, sizeof(path)));

    const char *order[] = {"b.ESP", "a.esp"};
    mod_vfs_set_plugin_order(order, 2);
    check_order("a.esp", 1700000060);
    check_order("b.esp", 1700000000);
    mod_vfs_set_plugin_order(order + 1, 1);
    check_order("a.esp", 1700000000);
    check_order("b.esp", 0);
    assert(allocation == allocations); // no per-file heap allocations
    for (fail_at = 1; fail_at <= allocations; ++fail_at) {
        allocation = 0;
        assert(!mod_vfs_configure("root", mods, 2));
        assert(!mod_vfs_is_active());
        assert(!mod_vfs_resolve("a.esp", path, sizeof(path), NULL));
    }
    fail_at = 0;
    const char *missing[] = {"first", "missing"};
    assert(!mod_vfs_configure("root", missing, 2));
    assert(!mod_vfs_is_active());
    const char *alias[] = {"alias"};
    assert(!mod_vfs_configure("root", alias, 1));
    assert(!mod_vfs_configure(long_path, mods, 2));
    const char *reversed[] = {"second", "first"};
    assert(mod_vfs_configure("root", reversed, 2));
    assert(mod_vfs_resolve("textures/a.dds", path, sizeof(path), NULL));
    assert(strcmp(path, "first/Textures/a.dds") == 0);
    size_t n = 0;
    const ModVFSDirEntry *merged = mod_vfs_dir_entries("Textures", &n);
    assert(n == 1 && strcmp(merged[0].real_path, path) == 0);
    assert(mod_vfs_configure("root", NULL, 0) && !mod_vfs_is_active());
    printf("mod_vfs_test: passed (%zu allocation failure points)\n", allocations);
    return 0;
}
