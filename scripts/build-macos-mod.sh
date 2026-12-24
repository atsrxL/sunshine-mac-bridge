#!/bin/bash
# Build and package the in-process macOS bridge. Re-run after editing Swift,
# Objective-C, C++ or UI sources. Dependencies and build objects are reused.
# Requires Xcode/SwiftPM, CMake, Ninja, pkg-config, Node/npm, ICU 78, OpenSSL 3
# and Opus. Uses the existing recursive submodule checkout.
set -euo pipefail

[[ $(uname -sm) == 'Darwin arm64' ]] || { echo 'Run on Apple Silicon macOS.' >&2; exit 1; }
root=$(cd "$(dirname "$0")/.." && pwd -P)
work="$root/cmake-build-mod"
deps="$work/deps"
build="$work/cmake-build-sunshine"
mkdir -p "$work/downloads" "$deps" "$work/tmp" "$work/dist"
if [[ ${1:-} != --locked ]]; then
    exec /usr/bin/lockf -k -t 0 "$work/package.lock" /bin/bash "$root/scripts/build-macos-mod.sh" --locked
fi
stage=
cleanup() {
    if [[ -n "$stage" ]]; then rm -rf "$stage"; fi
}
trap cleanup EXIT
export TMPDIR="$work/tmp/" CLANG_MODULE_CACHE_PATH="$work/module-cache"
export XDG_CACHE_HOME="$work/cache" npm_config_cache="$work/npm-cache" npm_config_userconfig=/dev/null
export npm_config_audit=false npm_config_fund=false SHOULD_SIGN=false
export MACOSX_DEPLOYMENT_TARGET=15.0
unset CODECOV_TOKEN GITHUB_REPOSITORY

# Reconstructable, checksum-pinned dependencies. The FFmpeg archive matches the
# build-deps gitlink a1fe2841cbc0d8c4501a1006d2d1cb88f219cc8c.
unpack() {
    local file=$1 digest=$2 url=$3 directory=$4
    local archive="$work/downloads/$file"
    if [[ ! -f "$archive" ]] || ! (cd "$work/downloads" && echo "$digest  $file" | shasum -a 256 -c -); then
        curl -qfLSs --retry 3 -o "$archive.part" "$url"
        (cd "$work/downloads" && echo "$digest  $file.part" | shasum -a 256 -c -)
        mv "$archive.part" "$archive"
    fi
    if [[ ! -e "$deps/$directory/.archive-$digest" ]]; then
        tar -xf "$archive" -C "$deps"
        touch "$deps/$directory/.archive-$digest"
    fi
}
unpack miniupnpc.tar.gz b9a1e57233216c5f62572de6d628e73e910f50cdb71e9c0eb89b169ce154d256 \
    https://github.com/miniupnp/miniupnp/releases/download/miniupnpc_2_3_5/miniupnpc-2.3.5.tar.gz miniupnpc-2.3.5
unpack boost.tar.xz 67acec02d0d118b5de9eb441f5fb707b3a1cdd884be00ca24b9a73c995511f74 \
    https://github.com/boostorg/boost/releases/download/boost-1.89.0/boost-1.89.0-cmake.tar.xz boost-1.89.0
unpack ffmpeg.tar.gz dac277b307498011e747019941e794514b2824ef73a574fec33f0cf85fbcd291 \
    https://github.com/LizardByte/build-deps/releases/download/v2026.910.121303/Darwin-arm64-ffmpeg.tar.gz ffmpeg

# CMake 4.5 checks source_group(TREE) strictly. locale.hpp is a sibling of locale/.
locale_cmake="$deps/boost-1.89.0/libs/locale/CMakeLists.txt"
if grep -q '/include/boost/locale" PREFIX "headers"' "$locale_cmake"; then
    sed -i '' 's@/include/boost/locale" PREFIX "headers"@/include/boost" PREFIX "headers"@' "$locale_cmake"
fi
cmake -S "$deps/miniupnpc-2.3.5" -B "$work/cmake-build-miniupnpc" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$deps/prefix" \
    -DUPNPC_BUILD_SHARED=OFF -DUPNPC_BUILD_TESTS=OFF -DUPNPC_BUILD_SAMPLE=OFF
cmake --build "$work/cmake-build-miniupnpc"
cmake --install "$work/cmake-build-miniupnpc"

# Use preinstalled dependencies; override these paths for other local prefixes.
icu=${ICU_ROOT:-$(brew --prefix icu4c@78)}
ssl=${OPENSSL_ROOT_DIR:-$(brew --prefix openssl@3)}
opus=${Opus_ROOT_DIR:-$(brew --prefix opus)}
export PKG_CONFIG_PATH="$deps/prefix/lib/pkgconfig:$ssl/lib/pkgconfig:$opus/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export BRANCH="$(git -C "$root" rev-parse --abbrev-ref HEAD)"
export COMMIT="$(git -C "$root" rev-parse HEAD)"
export BUILD_VERSION="${BUILD_VERSION:-v2026.914.233613}"
cmake -S "$root" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DSUNSHINE_MACOS_BRIDGE=ON \
    -DBUILD_DOCS=OFF -DBUILD_TESTS=OFF -DBOOST_USE_STATIC=ON -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DICU_ROOT="$icu" -DOPENSSL_ROOT_DIR="$ssl" -DOpus_ROOT_DIR="$opus" -DOpus_INCLUDE_DIR="$opus/include" \
    -DFETCHCONTENT_SOURCE_DIR_BOOST="$deps/boost-1.89.0" -DFFMPEG_PREPARED_BINARIES="$deps/ffmpeg" \
    "-DCMAKE_EXE_LINKER_FLAGS=-L\"$deps/prefix/lib\""
cmake --build "$build" --target sunshine web-ui --parallel "${BUILD_JOBS:-4}"

stage=$(mktemp -d "$work/dist/.package.XXXXXX")
cmake --install "$build" --prefix "$stage"
app="$stage/Sunshine.app"
bin="$app/Contents/MacOS/Sunshine"
assets="$app/Contents/Resources/assets"
test -s "$assets/apps.json"
test -s "$assets/web/index.html"
test -s "$app/Contents/Resources/sunshine.icns"
cp "$root/LICENSE" "$app/Contents/Resources/LICENSE"
rm -f "$assets/web/sunshine-esm-stats.json"
find "$app/Contents" -type f -name '*.dylib' -exec codesign --force --sign - {} \;
codesign --force --sign - --entitlements "$root/src_assets/macos/entitlements.plist" "$app"
codesign --verify --deep --strict -R='identifier "local.sunshine.DisplayBridge.Host"' "$app"
lipo "$bin" -verify_arch arm64
nm -gjU "$bin" > "$stage/exports.txt"
for entry in _sdb_control _sdb_start _sdb_stop _sdb_display_config; do
    grep -Fxq "$entry" "$stage/exports.txt" || { echo "Missing bridge entry point: $entry" >&2; exit 1; }
done

# Publish only a verified bundle. Swap with an existing artifact atomically;
# the old bundle then lives in our temporary stage and is cleaned on exit.
/usr/bin/python3 -I - "$app" "$work/dist/Sunshine.app" <<'PY'
import ctypes
import os
import sys

source, output = map(os.fsencode, sys.argv[1:])
rename = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).renamex_np
rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
rename.restype = ctypes.c_int
flag = 0x2 if os.path.lexists(output) else 0x4  # RENAME_SWAP or RENAME_EXCL
if rename(source, output, flag):
    err = ctypes.get_errno()
    raise OSError(err, os.strerror(err), os.fsdecode(output))
PY
echo "$work/dist/Sunshine.app"
