#!/bin/sh
# Continue across independent groups so the first failure does not hide others.
set -u
cd "$(dirname "$0")/../.."
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
failed=0
run() {
    name=$1; shift
    printf '\n=== %s ===\n' "$name"
    if "$@"; then printf 'PASS: %s\n' "$name"
    else printf 'FAIL: %s\n' "$name"; failed=$((failed+1)); fi
}
paths() {
    cc -std=c11 -Wall -Wextra -Werror -I runtime runtime/ios_paths.c ios/tests/path_test.c -o "$work/path" && "$work/path"
}
audio() {
    cc -std=c11 -Wall -Wextra -Werror -I runtime -I ios/src ios/src/audio_state.c ios/src/audio_pcm.c ios/tests/audio_test.c -lm -o "$work/audio" && "$work/audio"
}
touch() {
    cc -std=c11 -Wall -Wextra -Werror -I runtime runtime/ios_touch.c ios/tests/touch_test.c -lm -o "$work/touch" && "$work/touch"
}
run runtime sh ios/tests/run-host-tests.sh
run paths paths
run audio audio
run touch touch
run performance sh ios/tests/run-perf-tests.sh
run moltenvk-selector python3 ios/tests/test_moltenvk_selector.py
run game-manifest python3 ios/tests/test_game_manifest.py
printf '\nFailed test groups: %s\n' "$failed"
test "$failed" -eq 0
