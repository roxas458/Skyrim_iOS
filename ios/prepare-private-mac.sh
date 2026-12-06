#!/bin/sh
# Prepare public dependencies only, on a trusted macOS host.
set -eu
umask 077
test "$(uname -s)" = Darwin || { echo "A macOS host is required" >&2; exit 1; }
test -z "${CI:-}" && test -z "${GITHUB_ACTIONS:-}" || {
  echo "Run this setup on a trusted private host, not CI" >&2; exit 1;
}
test "$#" -eq 1 || { echo "Usage: sh ios/prepare-private-mac.sh /absolute/new/dependency-directory" >&2; exit 2; }
case "$1" in /*) ;; *) echo "Use an absolute directory" >&2; exit 2;; esac
repo=$(cd "$(dirname "$0")/.." && pwd -P)
python3 "$repo/ios/tools/private_environment.py" --require-toolchain
# Resolve the parent before creating anything; require a new path outside checkout.
parent=$(cd "$(dirname "$1")" && pwd -P)
dest="$parent/$(basename "$1")"
case "$dest/" in "$repo/"*) echo "Dependency directory must be outside the repository" >&2; exit 2;; esac
test ! -e "$dest" && test ! -L "$dest" || { echo "Choose a new dependency directory" >&2; exit 2; }
mkdir -m 700 "$dest"
pin=81541f6488c5feeace53867fc8ab612e578766da
git init "$dest/MoltenVK"
git -C "$dest/MoltenVK" remote add origin https://github.com/KhronosGroup/MoltenVK.git
git -C "$dest/MoltenVK" fetch --depth 1 origin "$pin"
git -C "$dest/MoltenVK" checkout --detach FETCH_HEAD
test "$(git -C "$dest/MoltenVK" rev-parse HEAD)" = "$pin"
(cd "$dest/MoltenVK" && ./fetchDependencies --ios && make ios)
package="$dest/MoltenVK/Package/Latest/MoltenVK"
python3 "$repo/ios/tools/private_environment.py" --moltenvk-package "$package" --require-environment
printf '\nMOLTENVK_PACKAGE=%s\n' "$package"
echo "Public dependencies prepared; no private game inputs or build used."
