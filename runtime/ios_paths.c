#include "ios_paths.h"
#include <ctype.h>
#include <fnmatch.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>

int ios_map_guest_path(const char *win, const char *game, const char *save, char *out, size_t cap) {
    if (!out || !cap) return 0;
    out[0] = 0;
    if (!win || !*win || !game || !save || game[0] != '/' || save[0] != '/') return 0;
    char tmp[1024];
    size_t n = strlen(win);
    if (n >= sizeof(tmp)) return 0;
    for (size_t i = 0; i <= n; ++i) tmp[i] = win[i] == '\\' ? '/' : win[i];
    const char *p = tmp, *root = game;
    if (p[0] && p[1] == ':') {
        if (!isalpha((unsigned char)p[0]) || p[2] != '/') return 0;
        p += 2;
    }
    if (p[0] == '/' && p[1] == '/') return 0; /* UNC and device paths */
    if (*p == '/') {
        ++p;
        if (!strncasecmp(p, "Skyrim/", 7)) p += 7;
        else if (!strcasecmp(p, "Skyrim")) p += 6;
        else if (!strncasecmp(p, "Users/Player/", 13)) { root = save; p += 13; }
        else { root = save; }
    }
    size_t used = strlen(root);
    if (used >= cap) return 0;
    memcpy(out, root, used + 1);
    while (*p) {
        while (*p == '/') ++p;
        if (!*p) break;
        const char *e = strchr(p, '/');
        size_t len = e ? (size_t)(e - p) : strlen(p);
        if (len == 1 && p[0] == '.') { p += len; continue; }
        if ((len == 2 && !memcmp(p, "..", 2)) || len > 255 || memchr(p, ':', len)) goto reject;
        if (used + 1 + len >= cap) goto reject;
        out[used++] = '/';
        memcpy(out + used, p, len);
        used += len;
        out[used] = 0;
        p += len;
    }
    return 1;
reject:
    out[0] = 0;
    return 0;
}
int ios_match_guest_name(const char *pattern, const char *name) {
    char p[260], n[260];
    size_t a = strlen(pattern), b = strlen(name);
    if (a >= sizeof(p) || b >= sizeof(n)) return 0;
    for (size_t i = 0; i <= a; ++i) p[i] = (char)tolower((unsigned char)pattern[i]);
    for (size_t i = 0; i <= b; ++i) n[i] = (char)tolower((unsigned char)name[i]);
    return fnmatch(p, n, 0) == 0;
}
