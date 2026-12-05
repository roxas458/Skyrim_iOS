#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cc -std=c11 -D_POSIX_C_SOURCE=200809L -Wall -Wextra -Werror -I runtime runtime/ios_perf.c ios/tests/perf_test.c -o "$work/perf"
"$work/perf"
