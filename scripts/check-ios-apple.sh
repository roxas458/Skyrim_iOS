#!/bin/bash
# Keep each result for diagnosis even when another check fails.
set -euo pipefail
cd "$(dirname "$0")/.."
dest=build/apple-checks
mkdir -p "$dest"
failed=0
run_check() {
    local name="$1"
    shift
    echo "Running $name"
    if "$@" >"$dest/$name.log" 2>&1; then
        echo "PASS $name"
    else
        echo "FAIL $name"
        grep -E 'error:|failed:|Undefined symbols|Assertion|FAILED|FAIL:' "$dest/$name.log" | head -40 || true
        tail -15 "$dest/$name.log"
        failed=1
    fi
}
run_check host python3 tools/build_ios.py host-check --jobs 4
run_check probe python3 tools/build_ios.py probe --jobs 4 --receipt "$dest/probe-validation.json"
run_check layout python3 tests/ios_layout_test.py
run_check launcher python3 tests/ios_launcher_test.py
run_check mods python3 tests/ios_mods_test.py
exit "$failed"
