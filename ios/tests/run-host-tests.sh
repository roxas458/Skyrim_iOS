#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM
cc -std=gnu11 -Wall -Wextra -Werror ios/src/runtime_probe.c ios/tests/probe_test.c -o "$work/probe"
"$work/probe"
cc -std=gnu11 -O2 -DSKYRIM_IOS -DGAME_SKYRIM -I runtime \
  ios/src/runtime_validation.c runtime/heap.c runtime/fpu.c ios/tests/runtime_test.c \
  -pthread -lm -o "$work/runtime"
"$work/runtime"

# Actual dispatcher, module registry and resolver with independently authored ABI functions.
cc -std=gnu11 -O2 -DSKYRIM_IOS -DGAME_SKYRIM -I runtime \
  ios/tests/runtime_abi_test.c runtime/dispatch.c runtime/modules.c runtime/shims.c \
  -pthread -lm -o "$work/runtime-abi"
"$work/runtime-abi"

cc -std=c11 -Wall -Wextra -Werror -I runtime ios/tests/pe_layout_test.c -o "$work/pe-layout"
"$work/pe-layout"
