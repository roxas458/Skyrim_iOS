#include "FNVSaveStore.h"
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static void put(const char *path, const void *data, size_t size) {
    FILE *f = fopen(path, "wb");
    assert(f && fwrite(data, 1, size, f) == size && fclose(f) == 0);
}

static void check(const char *path, const void *data, size_t size) {
    FILE *f = fopen(path, "rb");
    uint8_t bytes[128];
    assert(f && fread(bytes, 1, sizeof(bytes), f) == size && !memcmp(data, bytes, size));
    assert(fclose(f) == 0);
}

int main(int argc, char **argv) {
    assert(argc == 2 && !chdir(argv[1]));
    char root[] = "saves-XXXXXX";
    assert(mkdtemp(root) && !chdir(root) && !mkdir("Saves", 0700));
    uint8_t raw[80] = "TESV_SAVEGAME";
    raw[13] = 46; raw[17] = 9; raw[55] = 2; raw[59] = 2;
    assert(fnv_save_data(raw, sizeof(raw)));
    for (size_t n = 0; n < 79; ++n) assert(!fnv_save_data(raw, n));
    raw[17] = 12;
    assert(!fnv_save_data(raw, sizeof(raw)));
    raw[17] = 9;
    raw[16] = 255;
    assert(!fnv_save_data(raw, sizeof(raw)));
    raw[16] = 0;
    raw[58] = raw[62] = 255;
    assert(!fnv_save_data(raw, sizeof(raw)));
    raw[58] = raw[62] = 0;
    assert(!fnv_save_name("../slot.ess") && !fnv_save_name("a\\b.ess"));
    assert(!fnv_save_name(".ess") && !fnv_save_name("slot.ess.bak"));
    assert(fnv_save_name("Сохранение 1.ESS"));
    put("source", raw, sizeof(raw));
    put("plugin", "{}", 2);
    put("co", "abc", 3);
    put("invalid", "TESV_SAVEGAME", 13);
    assert(fnv_save_file("source") && !fnv_save_file("invalid"));
    assert(!symlink("source", "sym") && !fnv_save_file("sym"));
    assert(fnv_save_copy("Saves", "a.ess", "sym", NULL, NULL));
    assert(fnv_save_copy("Saves", "a.ess", "invalid", "co", "plugin") == EINVAL);
    assert(fnv_save_copy("Saves", "a.ess", "source", "co", "missing") == ENOENT);
    DIR *d = opendir("Saves");
    assert(d);
    for (struct dirent *e; (e = readdir(d));)
        assert(!strcmp(e->d_name, ".") || !strcmp(e->d_name, ".."));
    closedir(d);
    put("Saves/a.skse_plugins.json", "old", 3);
    assert(fnv_save_copy("Saves", "a.ess", "source", NULL, NULL) == EEXIST);
    check("Saves/a.skse_plugins.json", "old", 3);
    assert(!fnv_save_copy("Saves", "b.ESS", "source", "co", "plugin"));
    put("source", "changed", 7);
    check("Saves/b.ESS", raw, sizeof(raw));
    check("Saves/b.skse", "abc", 3);
    check("Saves/b.skse_plugins.json", "{}", 2);
    assert(!fnv_save_copy("Saves", "c.ess", "Saves/b.ESS", NULL, NULL));
    assert(fnv_save_copy("Saves", "c.ess", "Saves/b.ESS", "co", NULL) == EEXIST);
    assert(access("Saves/c.skse", F_OK) == -1);
    check("Saves/c.ess", raw, sizeof(raw));
    puts("PASS: save validation, co-save copies, no-clobber publication and cleanup");
    return 0;
}
