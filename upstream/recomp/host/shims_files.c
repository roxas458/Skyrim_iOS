// Files, directories, find-first/next, attributes and INI profile functions.
// Windows paths map onto the host: '\' -> '/', a drive letter or the game's install path maps to
// FNV_ROOT / SKYRIM_ROOT (default: the current directory, which holds Data/ and the INIs).
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include "shims.h"
#include "mod_vfs.h"

__attribute__((weak)) int mod_vfs_is_active(void) { return 0; }
__attribute__((weak)) int mod_vfs_extract_data_rel(const char *path, char *rel_out, size_t rel_cap) {
    (void)path; (void)rel_out; (void)rel_cap; return 0;
}
__attribute__((weak)) int mod_vfs_resolve(const char *rel_path, char *out_path, size_t out_cap, time_t *out_virtual_mtime) {
    (void)rel_path; (void)out_path; (void)out_cap; (void)out_virtual_mtime; return 0;
}
__attribute__((weak)) const ModVFSDirEntry *mod_vfs_dir_entries(const char *rel_dir, size_t *out_count) {
    (void)rel_dir; if (out_count) *out_count = 0; return NULL;
}

// Timed in shims_sync.c, so that a thread sitting in read() appears in the frame report beside
// the threads sitting in a wait. Every read the game makes of its archives comes through here.
// Defined weakly here as well as properly in shims_sync.c, so that the file-shim tests, which
// link this file on its own, still have something to call. In the real build the strong pair
// wins and the reads are counted.
uint64_t host_io_in(uint32_t bytes);
void host_io_out(uint32_t bytes, uint64_t t0);
__attribute__((weak)) uint64_t host_io_in(uint32_t bytes) { (void)bytes; return 0; }
__attribute__((weak)) void host_io_out(uint32_t bytes, uint64_t t0) { (void)bytes; (void)t0; }

__attribute__((weak)) void host_queue_io_apc(uint32_t fn, uint32_t err, uint32_t nbytes, uint32_t ov);
void host_queue_io_apc(uint32_t fn, uint32_t err, uint32_t nbytes, uint32_t ov) { (void)fn; (void)err; (void)nbytes; (void)ov; }

__attribute__((weak)) void skse_cosave_notify_save(const char *ess_host_path) { (void)ess_host_path; }
__attribute__((weak)) void skse_cosave_notify_load(const char *ess_host_path) { (void)ess_host_path; }
__attribute__((weak)) void skse_cosave_notify_delete(const char *ess_host_path) { (void)ess_host_path; }
__attribute__((weak)) void skse_cosave_notify_copy(const char *src_ess_host_path, const char *dst_ess_host_path) {
    (void)src_ess_host_path; (void)dst_ess_host_path;
}

static int ends_with_ess(const char *p) {
    if (!p) return 0;
    size_t n = strlen(p);
    return n >= 4 && strcasecmp(p + n - 4, ".ess") == 0;
}

static void existing_path_case(const char *path,char *out,size_t n) {
    if (!n) return;
    struct stat st;
    if (!lstat(path,&st)) { snprintf(out,n,"%s",path); return; }
    char result[1024]="",part[1024],candidate[1024];
    const char *p=path;
    if (*p=='/') { strcpy(result,"/"); p++; }
    while (*p) {
        while (*p=='/') p++;
        if (!*p) break;
        const char *end=strchr(p,'/');size_t length=end?(size_t)(end-p):strlen(p);
        if (length>=sizeof part) break;
        memcpy(part,p,length);part[length]=0;
        size_t used=strlen(result);const char *slash=used&&result[used-1]!='/'?"/":"";
        snprintf(candidate,sizeof candidate,"%s%s%s",result,slash,part);
        if (lstat(candidate,&st)) {
            DIR *directory=opendir(result[0]?result:".");
            if (directory) {
                struct dirent *entry;
                while ((entry=readdir(directory))) if (!strcasecmp(entry->d_name,part)) {
                    snprintf(part,sizeof part,"%s",entry->d_name);break;
                }
                closedir(directory);
            }
        }
        snprintf(candidate,sizeof candidate,"%s%s%s",result,slash,part);
        snprintf(result,sizeof result,"%s",candidate);
        p=end?end+1:p+length;
    }
    snprintf(out,n,"%s",result);
}

static void win_to_tmp(const char *win, char *tmp, size_t tmp_cap) {
    if (!tmp_cap) return;
    if (!win) { tmp[0] = 0; return; }
    const char *root = getenv("SKYRIM_ROOT");
    if (!root || !root[0]) root = getenv("FNV_ROOT");
    const char *user_dir = getenv("SKYRIM_USER_DIR");
    if (!user_dir || !user_dir[0]) user_dir = getenv("FNV_USER_DIR");
    size_t k = 0;
    const char *p = win;
    if (p[0] && p[1] == ':') {                         // "C:\Games\Skyrim\Data\x" -> root + rest
        p += 2;
        const char *game=NULL;
        for (const char *q=p;*q;q++) if ((q==p||q[-1]=='\\'||q[-1]=='/')
            && !strncasecmp(q,"Skyrim",6) && (!q[6]||q[6]=='\\'||q[6]=='/')) { game=q;break; }
        if (game) { p=game+6;if (*p) p++; }
        else if (*p == '\\'||*p=='/') p++;
        if (user_dir && user_dir[0] && !strncasecmp(p, "UserDocuments", 13) &&
            (!p[13] || p[13] == '\\' || p[13] == '/')) {
            p += 13;
            if (*p == '\\' || *p == '/') p++;
            k = (size_t)snprintf(tmp, tmp_cap, *p ? "%s/" : "%s", user_dir);
        } else {
            k = (size_t)snprintf(tmp, tmp_cap, "%s/", root ? root : ".");
        }
        if (k>=tmp_cap) k=tmp_cap-1;
    } else if (user_dir && user_dir[0] && !strncasecmp(p, "UserDocuments", 13) &&
               (!p[13] || p[13] == '\\' || p[13] == '/')) {
        p += 13;
        if (*p == '\\' || *p == '/') p++;
        k = (size_t)snprintf(tmp, tmp_cap, *p ? "%s/" : "%s", user_dir);
        if (k>=tmp_cap) k=tmp_cap-1;
    }
    for (; *p && k < tmp_cap - 1; p++) tmp[k++] = *p == '\\' ? '/' : *p;
    tmp[k] = 0;
}

static void host_path_with_mtime(const char *win, char *out, size_t n, time_t *out_mtime) {
    if (out_mtime) *out_mtime = 0;
    if (!n) return;
    if (!win) { out[0]=0; return; }
    char tmp[1024];
    win_to_tmp(win, tmp, sizeof tmp);
    if (mod_vfs_is_active()) {
        char rel[1024];
        if (mod_vfs_extract_data_rel(tmp, rel, sizeof rel)) {
            if (mod_vfs_resolve(rel, out, n, out_mtime)) return;
        }
    }
    existing_path_case(tmp,out,n);
}

void host_path(const char *win, char *out, size_t n) {
    host_path_with_mtime(win, out, n, NULL);
}

void w2a(uint32_t w, char *out, size_t n) {
    size_t i = 0; uint16_t ch;
    for (; i < n - 1; i++) { memcpy(&ch, MEM + w + 2 * i, 2); if (!ch) break; out[i] = ch < 0x80 ? (char)ch : '?'; }
    out[i] = 0;
}
uint32_t wlen(uint32_t w) { uint32_t i = 0; uint16_t ch; for (;; i++) { memcpy(&ch, MEM + w + 2 * i, 2); if (!ch) return i; } }

static int trace_files(void) { static _Thread_local int t = -1; if (t < 0) t = getenv("FNV_TRACE_FILES") != NULL; return t; }

// ---- files -----------------------------------------------------------------------------------
typedef struct {
    int fd;
    time_t virtual_mtime;
    char *host_path;         // only savegame handles need a retained path
    uint8_t ess_mode;       // 0=none, 1=read .ess, 2=write .ess
    uint8_t ess_load_fired;
    uint64_t ess_size;
    uint8_t ess_written, ess_failed;
    unsigned refs;
} FileObj;

// The table owns one reference. CloseHandle detaches the slot before calling
// file_close_obj. Hold this lock across lookup and retain so a concurrent close
// cannot free the object or recycle the descriptor underneath a pending read.
// Never hold either lock during I/O or plugin callbacks.
static pthread_mutex_t file_refs = PTHREAD_MUTEX_INITIALIZER;
static FileObj *fobj(uint32_t h) {
    pthread_mutex_lock(&file_refs);
    FileObj *f = handle_get(h, H_FILE);
    if (f) f->refs++;
    pthread_mutex_unlock(&file_refs);
    return f;
}
void file_close_obj(void *obj) {
    FileObj *f = obj;
    if (!f) return;
    pthread_mutex_lock(&file_refs);
    unsigned remaining = --f->refs;
    pthread_mutex_unlock(&file_refs);
    if (remaining) return;
    char *saved_path = f->host_path;
    int save_notify = (f->ess_mode == 2 && f->ess_written && !f->ess_failed && saved_path && saved_path[0]);
    if (f->fd >= 0 && close(f->fd) != 0) save_notify = 0;
    free(f);
    if (save_notify) skse_cosave_notify_save(saved_path);
    free(saved_path);
}

static void release_file(FileObj **f) { file_close_obj(*f); }
// Apple Clang and GCC run this on every normal return, including error paths.
#define FILE_REF(name, handle) FileObj *name __attribute__((cleanup(release_file))) = fobj(handle)

static uint32_t file_error(int error) {
    switch (error) {
        case EBADF: return 6;                         // ERROR_INVALID_HANDLE
        case ENOENT: return 2;
        case EEXIST: return 80;
        case ENOSPC: case EDQUOT: case EFBIG: return 112;         // ERROR_DISK_FULL
        case EACCES: case EPERM: case EISDIR: case EROFS: return 5;
        case EMFILE: case ENFILE: return 4;
        case EINVAL: return 87;
        default: return 29;                           // ERROR_WRITE_FAULT
    }
}
static int flush_fd(int fd) {
    int r;
    do { r = fsync(fd); } while (r < 0 && errno == EINTR);
    return r == 0;
}
static uint32_t open_file(const char *winpath, uint32_t access, uint32_t disp) {
    char path[1024]; time_t vmtime = 0;
    host_path_with_mtime(winpath, path, sizeof path, &vmtime);
    int fl = 0;
    if ((access & 0x40000000u) && (access & 0x80000000u)) fl = O_RDWR;
    else if (access & 0x40000000u) fl = O_WRONLY;
    else fl = O_RDONLY;
    switch (disp) {
    case 1: fl |= O_CREAT | O_EXCL; break;        // CREATE_NEW
    case 2: fl |= O_CREAT | O_TRUNC; break;       // CREATE_ALWAYS
    case 3: break;                                // OPEN_EXISTING
    case 4: fl |= O_CREAT; break;                 // OPEN_ALWAYS
    case 5: fl |= O_TRUNC; break;                 // TRUNCATE_EXISTING
    }
    if (disp < 1 || disp > 5 || ((fl & O_TRUNC) && (fl & O_ACCMODE) == O_RDONLY)) {
        SETERR(87);
        return 0xFFFFFFFFu;
    }
    int fd = open(path, fl, 0644);
    int error=fd<0?errno:0;
    if (trace_files()) fprintf(stderr, "[file] open %s (%s) -> %d errno=%d\n", winpath, path, fd,error);
    if (fd < 0) {
        SETERR(error == EEXIST ? 80 : (error == EMFILE || error == ENFILE) ? 4 : (error == EACCES || error == EPERM) ? 5 : 2);
        return 0xFFFFFFFFu;
    }
    FileObj *f = calloc(1, sizeof *f);
    if (!f) { close(fd); SETERR(8); return 0xFFFFFFFFu; }
    f->refs = 1;
    f->fd = fd;
    f->virtual_mtime = vmtime;
    if (ends_with_ess(path)) {
        f->host_path = strdup(path);
        if (!f->host_path) { close(fd); free(f); SETERR(8); return 0xFFFFFFFFu; }
        if ((fl & O_ACCMODE) != O_RDONLY) {
            f->ess_mode = 2;
        } else {
            struct stat st;
            if (fstat(fd, &st) == 0 && st.st_size > 0) {
                f->ess_mode = 1;
                f->ess_size = (uint64_t)st.st_size;
            }
        }
    }
    uint32_t h = handle_new(H_FILE, f);
    if (!h) { close(fd); free(f->host_path); free(f); SETERR(4); return 0xFFFFFFFFu; }
    return h;
}
SHIM(CreateFileA) { RET(c, open_file(GSTR(ARG(c, 0)), ARG(c, 1), ARG(c, 4)), 7); }
SHIM(CreateFileW) { char p[1024]; w2a(ARG(c, 0), p, sizeof p); RET(c, open_file(p, ARG(c, 1), ARG(c, 4)), 7); }
static void maybe_fire_ess_load(FileObj *f, uint64_t end_pos) {
    uint64_t thresh = f->ess_size >= 65536u ? (f->ess_size * 3u) / 4u : f->ess_size;
    if (end_pos >= thresh && !__atomic_exchange_n(&f->ess_load_fired, 1, __ATOMIC_RELAXED))
        skse_cosave_notify_load(f->host_path);
}
SHIM(ReadFile) {
    FILE_REF(f, ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), got = ARG(c, 3);
    ssize_t r = -1;
    if (f) {
        uint64_t t0 = host_io_in(n);
        do { r = read(f->fd, MEM + buf, n); } while (r < 0 && errno == EINTR);
        host_io_out(n, t0);
        if (r > 0 && f->ess_mode == 1 && !__atomic_load_n(&f->ess_load_fired, __ATOMIC_RELAXED)) {
            off_t cur = lseek(f->fd, 0, SEEK_CUR);
            if (cur > 0) maybe_fire_ess_load(f, (uint64_t)cur);
        }
    }
    if (got) P32(got, r > 0 ? (uint32_t)r : 0);
    RET(c, r >= 0, 5);
}
// A successful Win32 disk write must not silently lose a short POSIX write.
// For a failed partial save, keep the old cosave and report the byte count.
static int write_all(FileObj *f, int fd, const uint8_t *data, uint32_t size,
                     const off_t *offset, uint32_t *done) {
    *done = 0;
    if (offset && (*offset < 0 || *offset > INT64_MAX - size)) {
        errno = EINVAL;
    } else {
        while (*done < size) {
            ssize_t r = offset ? pwrite(fd, data + *done, size - *done, *offset + *done)
                               : write(fd, data + *done, size - *done);
            if (r < 0 && errno == EINTR) continue;
            if (r <= 0) { if (!r) errno = EIO; break; }
            *done += (uint32_t)r;
        }
        if (*done == size) {
            if (f && f->ess_mode == 2 && size) __atomic_store_n(&f->ess_written, 1, __ATOMIC_RELAXED);
            return 1;
        }
    }
    if (f && f->ess_mode == 2) __atomic_store_n(&f->ess_failed, 1, __ATOMIC_RELAXED);
    SETERR(file_error(errno));
    return 0;
}
SHIM(WriteFile) {
    uint32_t h = ARG(c, 0), buf = ARG(c, 1), n = ARG(c, 2), put = ARG(c, 3), done = 0;
    FILE_REF(f, h);
    int ok = 0;
    if (h >= 0x10 && h <= 0x13) ok = write_all(NULL, 2, MEM + buf, n, NULL, &done);
    else if (f) ok = write_all(f, f->fd, MEM + buf, n, NULL, &done);
    else SETERR(6);
    if (put) P32(put, done);
    RET(c, ok, 5);
}
static uint64_t unix_to_ft(time_t t) { return ((uint64_t)t + 11644473600ull) * 10000000ull; }
SHIM(ReadFileEx) {
    FILE_REF(f, ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), ov = ARG(c, 3), cb = ARG(c, 4);
    if (!f || !ov) { SETERR(6); RET(c, 0, 5); return; }
    off_t off = (off_t)(((uint64_t)G32(ov + 12) << 32) | G32(ov + 8));
    uint64_t t0 = host_io_in(n);
    ssize_t r;
    do { r = pread(f->fd, MEM + buf, n, off); } while (r < 0 && errno == EINTR);
    host_io_out(n, t0);
    if (r < 0) { SETERR(38); RET(c, 0, 5); return; }
    if (r > 0 && f->ess_mode == 1 && !__atomic_load_n(&f->ess_load_fired, __ATOMIC_RELAXED)) {
        maybe_fire_ess_load(f, (uint64_t)off + (uint64_t)r);
    }
    P32(ov, 0); P32(ov + 4, (uint32_t)r);
    host_queue_io_apc(cb, 0, (uint32_t)r, ov);
    SETERR(0); RET(c, 1, 5);
}
SHIM(WriteFileEx) {
    FILE_REF(f, ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), ov = ARG(c, 3), cb = ARG(c, 4);
    if (!f || !ov) { SETERR(6); RET(c, 0, 5); return; }
    off_t off = (off_t)(((uint64_t)G32(ov + 12) << 32) | G32(ov + 8));
    uint32_t done;
    if (!write_all(f, f->fd, MEM + buf, n, &off, &done)) { RET(c, 0, 5); return; }
    P32(ov, 0); P32(ov + 4, done);
    host_queue_io_apc(cb, 0, done, ov);
    SETERR(0); RET(c, 1, 5);
}
SHIM(PeekNamedPipe) { SETERR(6); RET(c, 0, 6); }
SHIM(GetFileTime) {
    FILE_REF(f, ARG(c, 0)); struct stat st;
    if (!f || fstat(f->fd, &st)) { SETERR(6); RET(c, 0, 4); return; }
    time_t mtime = f->virtual_mtime ? f->virtual_mtime : st.st_mtime;
    uint64_t ct = unix_to_ft(mtime), at = unix_to_ft(st.st_atime), wt = unix_to_ft(mtime);
    if (ARG(c, 1)) memcpy(MEM + ARG(c, 1), &ct, 8);
    if (ARG(c, 2)) memcpy(MEM + ARG(c, 2), &at, 8);
    if (ARG(c, 3)) memcpy(MEM + ARG(c, 3), &wt, 8);
    RET(c, 1, 4);
}
SHIM(SetFileTime) { FILE_REF(f, ARG(c, 0)); RET(c, f != NULL, 4); }
SHIM(GetFileInformationByHandle) {
    FILE_REF(f, ARG(c, 0)); uint32_t out = ARG(c, 1); struct stat st;
    if (!f || !out || fstat(f->fd, &st)) { SETERR(6); RET(c, 0, 2); return; }
    memset(MEM + out, 0, 52);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    uint64_t ft = unix_to_ft(f->virtual_mtime ? f->virtual_mtime : st.st_mtime);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)st.st_dev);
    P32(out + 32, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 36, (uint32_t)st.st_size);
    P32(out + 40, (uint32_t)st.st_nlink);
    P32(out + 44, (uint32_t)(st.st_ino >> 32)); P32(out + 48, (uint32_t)st.st_ino);
    RET(c, 1, 2);
}
SHIM(GetFileSize) {
    FILE_REF(f, ARG(c, 0)); struct stat st;
    if (!f || fstat(f->fd, &st)) { RET(c, 0xFFFFFFFFu, 2); return; }
    if (ARG(c, 1)) P32(ARG(c, 1), (uint32_t)((uint64_t)st.st_size >> 32));
    RET(c, (uint32_t)st.st_size, 2);
}
SHIM(GetFileSizeEx) {
    FILE_REF(f, ARG(c, 0)); struct stat st;
    if (!f || fstat(f->fd, &st)) { RET(c, 0, 2); return; }
    uint64_t sz = (uint64_t)st.st_size; memcpy(MEM + ARG(c, 1), &sz, 8);
    RET(c, 1, 2);
}
SHIM(SetFilePointer) {
    FILE_REF(f, ARG(c, 0)); int64_t d = (int32_t)ARG(c, 1);
    if (ARG(c, 2)) d = (int64_t)(((uint64_t)G32(ARG(c, 2)) << 32) | (uint32_t)ARG(c, 1));
    off_t r = f ? lseek(f->fd, d, (int)ARG(c, 3)) : -1;
    if (ARG(c, 2) && r >= 0) P32(ARG(c, 2), (uint32_t)((uint64_t)r >> 32));
    RET(c, r < 0 ? 0xFFFFFFFFu : (uint32_t)r, 4);
}
SHIM(SetFilePointerEx) {
    FILE_REF(f, ARG(c, 0));
    int64_t d = (int64_t)(((uint64_t)ARG(c, 2) << 32) | ARG(c, 1));
    off_t r = f ? lseek(f->fd, d, (int)ARG(c, 4)) : -1;
    if (ARG(c, 3) && r >= 0) { uint64_t v = (uint64_t)r; memcpy(MEM + ARG(c, 3), &v, 8); }
    RET(c, r >= 0, 5);
}
SHIM(SetEndOfFile) {
    FILE_REF(f, ARG(c, 0));
    off_t position = f ? lseek(f->fd, 0, SEEK_CUR) : -1;
    int ok = position >= 0 && ftruncate(f->fd, position) == 0;
    if (!ok) {
        SETERR(f ? file_error(errno) : 6);
        if (f && f->ess_mode == 2) __atomic_store_n(&f->ess_failed, 1, __ATOMIC_RELAXED);
    }
    RET(c, ok, 1);
}
SHIM(FlushFileBuffers) {
    FILE_REF(f, ARG(c, 0));
    int ok = f && flush_fd(f->fd);
    if (!ok) {
        SETERR(f ? file_error(errno) : 6);
        if (f && f->ess_mode == 2) __atomic_store_n(&f->ess_failed, 1, __ATOMIC_RELAXED);
    }
    RET(c, ok, 1);
}
SHIM(DeleteFileA) {
    char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p);
    int ok = (unlink(p) == 0);
    if (ok && ends_with_ess(p)) skse_cosave_notify_delete(p);
    RET(c, ok, 1);
}
SHIM(MoveFileA) {
    char a[1024], b[1024]; host_path(GSTR(ARG(c, 0)), a, sizeof a); host_path(GSTR(ARG(c, 1)), b, sizeof b);
    int ok = (rename(a, b) == 0);
    if (ok && ends_with_ess(b)) skse_cosave_notify_save(b);
    RET(c, ok, 2);
}
// Write beside the destination, then publish the complete file in one step.
// link() provides an atomic fail-if-exists operation without a check/rename gap.
typedef struct { char tmp[1060]; FILE *stream; } StagedFile;
static int stage_open(StagedFile *out, const char *path) {
    const char *slash = strrchr(path, '/');
    int prefix = slash ? (int)(slash - path + 1) : 0;
    snprintf(out->tmp, sizeof out->tmp, "%.*s.fnv-write-XXXXXX", prefix, path);
    int fd = mkstemp(out->tmp);
    if (fd < 0) return 0;
    out->stream = fdopen(fd, "wb");
    if (out->stream) return 1;
    int error = errno;
    close(fd);
    unlink(out->tmp);
    errno = error;
    return 0;
}
static int stage_finish(StagedFile *out, const char *path, int ok, int exclusive) {
    if (ok) ok = !ferror(out->stream) && !fflush(out->stream) && flush_fd(fileno(out->stream));
    int error = errno;
    if (fclose(out->stream) && ok) { error = errno; ok = 0; }
    if (ok) {
        ok = (exclusive ? link(out->tmp, path) : rename(out->tmp, path)) == 0;
        error = errno;
    }
    if (!ok || exclusive) unlink(out->tmp);
    errno = error;
    return ok;
}
static int copy_file(const char *from, const char *to, int exclusive) {
    FILE *in = fopen(from, "rb");
    if (!in) return 0;
    struct stat src, dst;
    int ok = !fstat(fileno(in), &src);
    if (ok && !S_ISREG(src.st_mode)) { ok = 0; errno = EACCES; }
    if (ok && !stat(to, &dst)) {
        if (exclusive) { ok = 0; errno = EEXIST; }
        else if (!S_ISREG(dst.st_mode) || (src.st_dev == dst.st_dev && src.st_ino == dst.st_ino)) {
            ok = 0; errno = EACCES;
        }
    }
    StagedFile out;
    if (!ok || !stage_open(&out, to)) {
        int error = errno;
        fclose(in);
        errno = error;
        return 0;
    }
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, in)) > 0) {
        if (fwrite(buf, 1, n, out.stream) != n) { ok = 0; break; }
    }
    if (ferror(in)) ok = 0;
    if (fclose(in)) ok = 0;
    return stage_finish(&out, to, ok, exclusive);
}
SHIM(CopyFileA) {
    char a[1024], b[1024]; host_path(GSTR(ARG(c, 0)), a, sizeof a); host_path(GSTR(ARG(c, 1)), b, sizeof b);
    int ok = copy_file(a, b, ARG(c, 2) != 0);
    if (!ok) SETERR(file_error(errno));
    else if (ends_with_ess(b)) skse_cosave_notify_copy(a, b);
    RET(c, ok, 3);
}
SHIM(CreateDirectoryA) {
    char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p);
    int r = mkdir(p, 0755);
    if (r != 0) SETERR(errno == EEXIST ? 183 : (errno == ENOENT ? 3 : 5));
    RET(c, r == 0, 2);
}
SHIM(GetFileAttributesA) {
    char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); struct stat st;
    if (stat(p, &st)) { SETERR(2); RET(c, 0xFFFFFFFFu, 1); return; }
    RET(c, S_ISDIR(st.st_mode) ? 0x10 : 0x80, 1);
}
SHIM(GetFileAttributesExA) {
    char p[1024]; time_t vmtime = 0;
    host_path_with_mtime(GSTR(ARG(c, 0)), p, sizeof p, &vmtime);
    uint32_t out = ARG(c, 2); struct stat st;
    if (!out || stat(p, &st)) { SETERR(2); RET(c, 0, 3); return; }
    memset(MEM + out, 0, 36);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    uint64_t ft = unix_to_ft(vmtime ? vmtime : st.st_mtime);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 32, (uint32_t)st.st_size);
    RET(c, 1, 3);
}
SHIM(GetDiskFreeSpaceExA) {
    char p[1024]; const char *dir = GSTR(ARG(c, 0));
    if (dir && dir[0]) host_path(dir, p, sizeof p); else snprintf(p, sizeof p, ".");
    struct statvfs vfs;
    if (statvfs(p, &vfs) && statvfs(".", &vfs)) { SETERR(3); RET(c, 0, 4); return; }
    uint64_t avail = (uint64_t)vfs.f_bavail * vfs.f_frsize;
    uint64_t total = (uint64_t)vfs.f_blocks * vfs.f_frsize;
    uint64_t freeb = (uint64_t)vfs.f_bfree * vfs.f_frsize;
    if (ARG(c, 1)) memcpy(MEM + ARG(c, 1), &avail, 8);
    if (ARG(c, 2)) memcpy(MEM + ARG(c, 2), &total, 8);
    if (ARG(c, 3)) memcpy(MEM + ARG(c, 3), &freeb, 8);
    RET(c, 1, 4);
}
SHIM(GetCurrentDirectoryA) {
    uint32_t n = ARG(c, 0), buf = ARG(c, 1);
    const char *d = "C:\\Games\\Skyrim"; uint32_t l = (uint32_t)strlen(d);
    if (n > l) { memcpy(MEM + buf, d, l + 1); RET(c, l, 2); } else RET(c, l + 1, 2);
}
SHIM(GetFullPathNameA) {
    const char *in = GSTR(ARG(c, 0)); uint32_t n = ARG(c, 1), buf = ARG(c, 2), fp = ARG(c, 3);
    char out[1024];
    if (in[0] && in[1] == ':') snprintf(out, sizeof out, "%s", in);
    else snprintf(out, sizeof out, "C:\\Games\\Skyrim\\%s", in);
    uint32_t l = (uint32_t)strlen(out);
    if (n > l) { memcpy(MEM + buf, out, l + 1); if (fp) { char *s = strrchr((char *)MEM + buf, '\\'); P32(fp, s ? buf + (uint32_t)(s - (char *)(MEM + buf)) + 1 : buf); } RET(c, l, 4); }
    else RET(c, l + 1, 4);
}
SHIM(GetDriveTypeA) { RET(c, 3, 1); }   // DRIVE_FIXED
SHIM(CompareFileTime) {
    uint64_t a, b; memcpy(&a, MEM + ARG(c, 0), 8); memcpy(&b, MEM + ARG(c, 1), 8);
    RET(c, a < b ? 0xFFFFFFFFu : a > b, 2);
}

// ---- FindFirstFile / FindNextFile ------------------------------------------------------------
typedef struct {
    DIR *d;
    char dir[1024];
    char pat[256];
    const ModVFSDirEntry *vfs_entries;
    size_t vfs_count;
    size_t vfs_idx;
} FindObj;

static int find_fill_entry(const char *name, const char *full_path, time_t vmtime, uint32_t out) {
    struct stat st;
    if (stat(full_path, &st)) return 0;
    memset(MEM + out, 0, 320);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    uint64_t ft = unix_to_ft(vmtime ? vmtime : st.st_mtime);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 32, (uint32_t)st.st_size);
    snprintf((char *)MEM + out + 44, 260, "%s", name);
    return 1;
}

static int find_fill(FindObj *f, uint32_t out) {
    if (f->vfs_entries) {
        while (f->vfs_idx < f->vfs_count) {
            const ModVFSDirEntry *ve = &f->vfs_entries[f->vfs_idx++];
            if (fnmatch(f->pat, ve->name, FNM_CASEFOLD)) continue;
            if (find_fill_entry(ve->name, ve->real_path, ve->virtual_mtime, out)) return 1;
        }
        return 0;
    }
    struct dirent *e;
    while (f->d && (e = readdir(f->d))) {
        if (e->d_name[0] == '.' && e->d_name[1] == '_') continue;     // exFAT AppleDouble junk
        if (fnmatch(f->pat, e->d_name, FNM_CASEFOLD)) continue;
        char full[1400]; snprintf(full, sizeof full, "%s/%s", f->dir, e->d_name);
        if (find_fill_entry(e->d_name, full, 0, out)) return 1;
    }
    return 0;
}

static uint32_t publish_search(FindObj *f) {
    uint32_t h = handle_new(H_FIND, f);
    if (h) return h;
    if (f->d) closedir(f->d);
    free(f);
    SETERR(4);
    return 0xFFFFFFFFu;
}
SHIM(FindFirstFileA) {
    const char *win = GSTR(ARG(c, 0));
    char raw[1024];
    win_to_tmp(win, raw, sizeof raw);
    FindObj *f = calloc(1, sizeof *f);
    if (!f) { SETERR(8); RET(c, 0xFFFFFFFFu, 2); return; }
    char *slash = strrchr(raw, '/');
    char dir_raw[1024];
    if (slash) {
        *slash = 0;
        snprintf(dir_raw, sizeof dir_raw, "%s", raw[0] ? raw : "/");
        snprintf(f->pat, sizeof f->pat, "%s", slash + 1);
    } else {
        snprintf(dir_raw, sizeof dir_raw, ".");
        snprintf(f->pat, sizeof f->pat, "%s", raw);
    }

    if (mod_vfs_is_active()) {
        char rel_dir[1024];
        if (mod_vfs_extract_data_rel(dir_raw, rel_dir, sizeof rel_dir)) {
            size_t count = 0;
            const ModVFSDirEntry *entries = mod_vfs_dir_entries(rel_dir, &count);
            if (entries) {
                f->vfs_entries = entries;
                f->vfs_count = count;
                f->vfs_idx = 0;
                if (!find_fill(f, ARG(c, 1))) { free(f); SETERR(2); RET(c, 0xFFFFFFFFu, 2); return; }
                RET(c, publish_search(f), 2);
                return;
            }
        }
    }

    existing_path_case(dir_raw, f->dir, sizeof f->dir);
    f->d = opendir(f->dir);
    if (!f->d || !find_fill(f, ARG(c, 1))) { if (f->d) closedir(f->d); free(f); SETERR(2); RET(c, 0xFFFFFFFFu, 2); return; }
    RET(c, publish_search(f), 2);
}
static pthread_mutex_t search_lock = PTHREAD_MUTEX_INITIALIZER;
SHIM(FindNextFileA) {
    pthread_mutex_lock(&search_lock);
    FindObj *f = handle_get(ARG(c, 0), H_FIND);
    int ok = f && find_fill(f, ARG(c, 1));
    pthread_mutex_unlock(&search_lock);
    if (!ok) SETERR(18);    // ERROR_NO_MORE_FILES
    RET(c, ok, 2);
}
SHIM(FindClose) {
    pthread_mutex_lock(&search_lock);
    FindObj *f = handle_get(ARG(c, 0), H_FIND);
    int ok = f != NULL;
    if (f) {
        handle_close(ARG(c, 0));
        if (f->d) closedir(f->d);
        free(f);
    } else SETERR(6);
    pthread_mutex_unlock(&search_lock);
    RET(c, ok, 1);
}

// ---- INI profile functions (Skyrim.ini & friends) ----------------------------------------------
static int ini_get(const char *file, const char *sec, const char *key, char *out, size_t n) {
    if (!file || !sec || !key || !n) return 0;
    char p[1024]; host_path(file, p, sizeof p);
    FILE *f = fopen(p, "r");
    if (trace_files()) fprintf(stderr,"[ini] read %s (%s) section=%s key=%s opened=%d\n",file,p,sec,key,f!=NULL);
    if (!f) return 0;
    char line[2048], cur[256] = ""; int found = 0;
    while (fgets(line, sizeof line, f)) {
        char *s = line; while (*s == ' ' || *s == '\t') s++;
        if (*s == '[') { char *e = strchr(s, ']'); if (e) { *e = 0; snprintf(cur, sizeof cur, "%s", s + 1); } continue; }
        if (strcasecmp(cur, sec)) continue;
        char *eq = strchr(s, '='); if (!eq) continue;
        *eq = 0; char *k = s, *v = eq + 1;
        for (char *t = eq; t > k && (t[-1] == ' ' || t[-1] == '\t'); t--) t[-1] = 0;
        if (strcasecmp(k, key)) continue;
        v[strcspn(v, "\r\n")] = 0;
        while (*v == ' ' || *v == '\t') v++;
        size_t vl = strlen(v);
        while (vl && (v[vl - 1] == ' ' || v[vl - 1] == '\t')) v[--vl] = 0;
        // Windows strips one pair of matching surrounding quotes from profile values
        if (vl >= 2 && (v[0] == '"' || v[0] == '\'') && v[vl - 1] == v[0]) { v[vl - 1] = 0; v++; }
        snprintf(out, n, "%s", v); found = 1; break;
    }
    fclose(f);
    return found;
}
SHIM(GetPrivateProfileStringA) {
    const char *sec = GSTR(ARG(c, 0)), *key = GSTR(ARG(c, 1)), *def = GSTR(ARG(c, 2));
    uint32_t buf = ARG(c, 3), n = ARG(c, 4); const char *file = GSTR(ARG(c, 5));
    if (!n || !buf || (uint64_t)buf + n > (1ull << 32)) { RET(c, 0, 6); return; }
    char v[2048];
    if (!sec || !key || !ini_get(file, sec, key, v, sizeof v)) snprintf(v, sizeof v, "%s", def ? def : "");
    uint32_t l = (uint32_t)strlen(v); if (l >= n) l = n - 1;
    memcpy(MEM + buf, v, l); MEM[buf + l] = 0;
    RET(c, l, 6);
}
SHIM(GetPrivateProfileIntA) {
    char v[256];
    uint32_t r = ini_get(GSTR(ARG(c, 3)), GSTR(ARG(c, 0)), GSTR(ARG(c, 1)), v, sizeof v) ? (uint32_t)strtol(v, NULL, 0) : ARG(c, 2);
    RET(c, r, 4);
}
// INI write: replace key in its section, or append to the section, or append a new section.
// A NULL key deletes the section, a NULL value deletes the key (Windows semantics).
static int update_ini(const char *path, const char *sec, const char *key, const char *val) {
    FILE *in = fopen(path, "r");
    if (!in && errno != ENOENT) return 0;
    StagedFile out;
    if (!stage_open(&out, path)) {
        int error = errno;
        if (in) fclose(in);
        errno = error;
        return 0;
    }
    char *line = NULL;
    size_t cap = 0;
    ssize_t length;
    int in_sec = 0, done = 0, newline = 1;
    while (in && (length = getline(&line, &cap, in)) > 0) {
        char *t = line;
        while (*t == ' ' || *t == '\t') t++;
        char *end = *t == '[' ? strchr(t, ']') : NULL;
        if (end) {
            if (in_sec && !done && key && val) {
                fprintf(out.stream, "%s=%s\n", key, val);
                done = 1;
            }
            size_t n = (size_t)(end - t - 1);
            in_sec = strlen(sec) == n && !strncasecmp(t + 1, sec, n);
            if (in_sec && !key) continue;
        } else if (in_sec) {
            if (!key) continue;
            char *eq = strchr(t, '=');
            if (eq) {
                while (eq > t && (eq[-1] == ' ' || eq[-1] == '\t')) eq--;
                size_t n = (size_t)(eq - t);
                if (strlen(key) == n && !strncasecmp(t, key, n)) {
                    if (val && !done) fprintf(out.stream, "%s=%s\n", key, val);
                    done = 1;
                    continue;
                }
            }
        }
        fwrite(line, 1, (size_t)length, out.stream);
        newline = line[length - 1] == '\n';
    }
    free(line);
    int ok = !in || (feof(in) && !ferror(in));
    if (in && fclose(in)) ok = 0;
    if (ok && key && val && !done) {
        if (!newline) fputc('\n', out.stream);
        if (!in_sec) fprintf(out.stream, "[%s]\n", sec);
        fprintf(out.stream, "%s=%s\n", key, val);
    }
    return stage_finish(&out, path, ok, 0);
}
SHIM(WritePrivateProfileStringA) {
    const char *sec = GSTR(ARG(c, 0)), *key = GSTR(ARG(c, 1)), *val = GSTR(ARG(c, 2)), *file = GSTR(ARG(c, 3));
    if (!sec || !file) { RET(c, 0, 4); return; }   // No cached writes to flush.
    char p[1024]; host_path(file, p, sizeof p);
    static pthread_mutex_t ini_lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&ini_lock);
    int ok = update_ini(p, sec, key, val);
    if (!ok) SETERR(file_error(errno));
    pthread_mutex_unlock(&ini_lock);
    RET(c, ok, 4);
}

SHIM_TABLE(file_shims,
    E(CreateFileA) E(CreateFileW) E(ReadFile) E(WriteFile) E(ReadFileEx) E(WriteFileEx) E(PeekNamedPipe)
    E(GetFileTime) E(SetFileTime) E(GetFileInformationByHandle) E(GetFileSize) E(GetFileSizeEx) E(SetFilePointer)
    E(SetFilePointerEx) E(SetEndOfFile) E(FlushFileBuffers) E(DeleteFileA) E(MoveFileA) E(CopyFileA)
    E(CreateDirectoryA) E(GetFileAttributesA) E(GetFileAttributesExA) E(GetDiskFreeSpaceExA)
    E(GetCurrentDirectoryA) E(GetFullPathNameA) E(GetDriveTypeA)
    E(CompareFileTime) E(FindFirstFileA) E(FindNextFileA) E(FindClose) E(GetPrivateProfileStringA)
    E(GetPrivateProfileIntA) E(WritePrivateProfileStringA))
