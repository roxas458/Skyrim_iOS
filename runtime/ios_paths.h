#pragma once
#include <stddef.h>
/* Return 1 for a safe lexical mapping (file need not exist), 0 on rejection.
 * Absolute host roots are trusted application-controlled directories. */
int ios_map_guest_path(const char *win, const char *game, const char *save, char *out, size_t cap);
int ios_match_guest_name(const char *pattern, const char *name);
