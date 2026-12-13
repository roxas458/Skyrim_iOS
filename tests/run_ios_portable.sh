#!/usr/bin/env bash
# Portable paths through the iOS sources. Actual Metal and UIKit require the Apple SDK.
set -euo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
h=upstream/recomp/host
flags=(-O2 -std=gnu11 -Iios -I"$h" -Iupstream/recomp -include tests/linux_time.h -pthread)
for test in sampler_key critical_section_cache prewarm_policy metal_resource_keys metal_memory_policy frame_pacing_policy touch_camera_math hud_policy game_file_check; do
    cc "${flags[@]}" -Wall -Wextra -Werror -Wno-missing-field-initializers "tests/${test}_test.c" -lm -o "$tmp/$test"
    "$tmp/$test"
done
cc "${flags[@]}" tests/ios_pad_reset_test.c ios/FNVPad.c -lm -o "$tmp/pad"
"$tmp/pad"
cc "${flags[@]}" -DFNV_PROBE tests/ios_input_display_test.c ios/{FNVDisplay,FNVPad,FNVProbe,ProbeRuntime}.c \
    "$h"/{d3d9,d3d9_null,dinput,gheap,com,input}.c -lm -o "$tmp/ios-input"
"$tmp/ios-input"
if [[ "${1:-}" == input ]]; then exit 0; fi
cc "${flags[@]}" tests/runtime_dispatch_test.c upstream/recomp/rt_dispatch.c -o "$tmp/dispatch"
"$tmp/dispatch"
strip_flag=-Wl,--gc-sections
if [[ $(uname -s) == Darwin ]]; then strip_flag=-Wl,-dead_strip; fi
cc "${flags[@]}" -ffunction-sections -fdata-sections tests/ios_loader_test.c "$strip_flag" -o "$tmp/loader"
"$tmp/loader" "$tmp/fixture.bin"
cc "${flags[@]}" tests/save_store_test.c ios/FNVSaveStore.c -o "$tmp/save-store"
"$tmp/save-store" "$tmp"
for test in sync_shims file_shims_case virtual_alloc mod_vfs ios_object_cache verify_ipa codemagic_ios app_identity ios_build_inputs codec_fallback probe_runtime astc_pool skse world_state load_screen_host text_entry inline_atomics sse_callother startup_gate; do
    python3 "tests/${test}_test.py"
done
