#!/bin/bash
# Same suite on Linux by default, or macOS for deliberate parity verification.
set -eu
cd "$(dirname "$0")/.."
# This fork starts after the older FNV revisions. Preserve explicit
# historical runs where the original Git objects are available.
export PYTHONDONTWRITEBYTECODE=1
reference_case() {
    local test_name=$1
    shift
    for revision in "$@"; do
        if ! git cat-file -e "$revision^{commit}" 2>/dev/null; then
            echo "SKIP: $test_name historical comparison requires commit $revision" >&2
            if [ "${REQUIRE_REFERENCE:-0}" = 1 ] || [ "${CI:-false}" = true ]; then return 1; fi
            return 0
        fi
    done
    python3 "tests/${test_name}_test.py" --reference
}
case "${1:-}" in
  media)
    bash tests/run.sh
    python3 tests/audio_shims_test.py
    reference_case mmio_ioproc 7006785
    python3 tests/mmio_ioproc_test.py
    reference_case dsound_lifetime ab36dd5 499fa3d
    python3 tests/dsound_lifetime_test.py
    python3 tests/bink_shims_test.py
    bash tests/run_ios_portable.sh input
    python3 tests/guest_diagnostics_test.py
    python3 tests/calltrace_equivalence_test.py
    ;;
  texture)
    python3 tests/texture_residency_test.py
    reference_case texture_lifetime 5e803ea
    reference_case texture_copy 5e803ea
    python3 tests/texture_lifetime_test.py
    python3 tests/texture_copy_test.py
    python3 tests/heap_diagnostics_test.py
    ;;
  *) echo "Usage: $0 {media|texture}" >&2; exit 2 ;;
esac
