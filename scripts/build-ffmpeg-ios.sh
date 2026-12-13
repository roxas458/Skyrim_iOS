#!/bin/bash
# Static iPhoneOS audio libraries used by the XAudio2 host. No demuxers or networking.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
prefix="$PWD/deps/ffmpeg-ios"
if [[ -e "$prefix" ]]; then
    echo 'The FFmpeg destination already exists. Use a clean checkout.' >&2
    exit 1
fi
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
compiler=$(xcrun --sdk iphoneos --find clang)
mkdir -p deps
work=$(mktemp -d "$PWD/deps/ffmpeg-build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
commit=f893221c8d89cb798b829bebe71d55e1a3f242fd
digest=88cfb94268e0d2207323abaeaccd10ae801c39e4ba7093bf5d1f2bb82c6b66ac
curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 2 --max-time 180 \
    "https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/$commit" -o source.tar.gz
printf '%s  source.tar.gz\n' "$digest" | shasum -a 256 -c -
tar -xzf source.tar.gz
cd "FFmpeg-$commit"
./configure --prefix="$work/prefix" --enable-cross-compile --target-os=darwin \
    --arch=aarch64 --cc="$compiler" --sysroot="$sdk" \
    --extra-cflags="-arch arm64 -miphoneos-version-min=18.0" \
    --extra-ldflags="-arch arm64 -miphoneos-version-min=18.0" \
    --disable-everything --disable-autodetect --disable-programs --disable-doc \
    --disable-network --disable-asm --disable-avdevice --disable-avformat \
    --disable-avfilter --disable-swscale --enable-avcodec --enable-avutil \
    --enable-swresample --enable-decoder=wmav2,wmapro,adpcm_ms,adpcm_ima_wav \
    --enable-static --disable-shared
for decoder in WMAV2 WMAPRO ADPCM_MS ADPCM_IMA_WAV; do
    grep -q "^#define CONFIG_${decoder}_DECODER 1$" config_components.h
done
make -j4
make install
for lib in avcodec avutil swresample; do
    xcrun lipo "$work/prefix/lib/lib$lib.a" -verify_arch arm64
done
mkdir -p "$work/prefix/licenses"
cp COPYING.LGPLv2.1 "$work/prefix/licenses/ffmpeg-COPYING.LGPLv2.1"
cp LICENSE.md "$work/prefix/licenses/ffmpeg-LICENSE.md"
printf 'FFmpeg source https://github.com/FFmpeg/FFmpeg/tree/%s\nBuild recipe scripts/build-ffmpeg-ios.sh\n' "$commit" > "$work/prefix/licenses/ffmpeg-source.txt"
mv "$work/prefix" "$prefix"
