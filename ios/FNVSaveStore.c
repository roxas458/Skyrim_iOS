#include "FNVSaveStore.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#define JSON_SUFFIX ".skse_plugins.json"

bool fnv_save_name(const char *name) {
    if (!name || name[0] == '.') return false;
    size_t n = strlen(name);
    if (n <= 4 || n - 4 + sizeof(JSON_SUFFIX) - 1 > NAME_MAX || strcasecmp(name + n - 4, ".ess"))
        return false;
    for (const unsigned char *p = (const unsigned char *)name; *p; ++p)
        if (*p < 32 || *p == 127 || *p == '/' || *p == '\\' || *p == ':') return false;
    return true;
}

static uint32_t le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// The uncompressed LE screenshot follows the variable length header. Width
// and height occupy the last 8 bytes of that header. Never multiply dimensions
// obtained from a file before bounding them.
static size_t header_end(const uint8_t *prefix, uint64_t size) {
    if (size < 21 || memcmp(prefix, "TESV_SAVEGAME", 13)) return 0;
    uint32_t n = le32(prefix + 13), version = le32(prefix + 17);
    if (version < 7 || version > 9 || n < 46 || n > size - 21) return 0;
    return (size_t)n + 17;
}

static bool thumbnail_fits(const uint8_t *dimensions, uint64_t remaining) {
    uint32_t w = le32(dimensions), h = le32(dimensions + 4);
    return w && h && w <= (remaining - 4) / 3 / h;
}

bool fnv_save_data(const void *data, size_t size) {
    size_t end = data ? header_end(data, size) : 0;
    return end && thumbnail_fits((const uint8_t *)data + end - 8, size - end);
}

static bool valid_fd(int fd, off_t size) {
    uint8_t prefix[21], dimensions[8];
    if (pread(fd, prefix, sizeof(prefix), 0) != sizeof(prefix)) return false;
    size_t end = header_end(prefix, size);
    return end && pread(fd, dimensions, 8, (off_t)end - 8) == 8 &&
           thumbnail_fits(dimensions, size - end);
}

bool fnv_save_file(const char *path) {
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return false;
    struct stat s;
    bool ok = !fstat(fd, &s) && S_ISREG(s.st_mode) && valid_fd(fd, s.st_size);
    close(fd);
    return ok;
}

static int stage(int input, int output, bool ess) {
    struct stat before, after;
    if (fstat(input, &before)) return errno;
    if (!S_ISREG(before.st_mode) || before.st_size <= 0) return EINVAL;
    if (ess && !valid_fd(input, before.st_size)) return EINVAL;
    char buffer[65536];
    off_t left = before.st_size;
    while (left) {
        size_t want = left < (off_t)sizeof(buffer) ? (size_t)left : sizeof(buffer);
        ssize_t got = read(input, buffer, want);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return got < 0 ? errno : EIO;
        for (ssize_t pos = 0; pos < got;) {
            ssize_t n = write(output, buffer + pos, got - pos);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return n < 0 ? errno : EIO;
            pos += n;
        }
        left -= got;
    }
    if (fstat(input, &after)) return errno;
#ifdef __APPLE__
    struct timespec t1 = before.st_mtimespec, t2 = after.st_mtimespec;
#else
    struct timespec t1 = before.st_mtim, t2 = after.st_mtim;
#endif
    if (before.st_size != after.st_size || t1.tv_sec != t2.tv_sec || t1.tv_nsec != t2.tv_nsec)
        return EBUSY;
    if (ess && !valid_fd(output, before.st_size)) return EINVAL;
    return fsync(output) ? errno : 0;
}

int fnv_save_copy(const char *directory, const char *name, const char *ess,
                  const char *skse, const char *plugins_json) {
    if (!directory || !ess || !fnv_save_name(name)) return EINVAL;
    const char *sources[] = {skse, plugins_json, ess};
    char leaves[3][NAME_MAX + 1], temporary[3][64] = {{0}};
    int stem = (int)strlen(name) - 4;
    snprintf(leaves[0], sizeof(leaves[0]), "%.*s.skse", stem, name);
    snprintf(leaves[1], sizeof(leaves[1]), "%.*s" JSON_SUFFIX, stem, name);
    snprintf(leaves[2], sizeof(leaves[2]), "%s", name);
    int dir = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dir < 0) return errno;
    int err = 0;
    bool published[3] = {false};
    for (int i = 0; i < 3; i++) {
        struct stat st;
        if (!fstatat(dir, leaves[i], &st, AT_SYMLINK_NOFOLLOW)) { err = EEXIST; break; }
        if (errno != ENOENT) { err = errno; break; }
    }
    for (int i = 0; !err && i < 3; i++) {
        if (!sources[i]) continue;
        int in = open(sources[i], O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (in < 0) { err = errno; break; }
        snprintf(temporary[i], sizeof(temporary[i]), ".save-%08x%08x.tmp", arc4random(), arc4random());
        int out = openat(dir, temporary[i], O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (out < 0) {
            err = errno;
            temporary[i][0] = 0;
        } else {
            err = stage(in, out, i == 2);
            if (close(out) && !err) err = errno;
        }
        close(in);
    }
    // Exclusive links commit the ESS last. Interrupted work cannot publish a
    // partial ESS, and a slot created while staging will never be overwritten.
    for (int i = 0; !err && i < 3; i++) {
        if (!sources[i]) continue;
        if (linkat(dir, temporary[i], dir, leaves[i], 0)) err = errno;
        else published[i] = true;
    }
    for (int i = 0; i < 3; i++) {
        if (err && published[i]) unlinkat(dir, leaves[i], 0);
        if (temporary[i][0]) unlinkat(dir, temporary[i], 0);
    }
    close(dir);
    return err;
}
