#!/bin/bash
# Run only against test doubles. No host, screen changes or capture permission required.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$PWD/cmake-build-verify"
mkdir -p "$work"
t=$(mktemp -d "$work/bridge.XXXXXX")
trap 'rm -rf "$t"' EXIT
swift test --package-path src/platform/macos/bridge --scratch-path "$work/swift"
python3 tests/integration/macos_display_bridge.py "$t"
p=src/platform/macos
xcrun clang -fobjc-arc -c "$p/sck_video.m" -DSCStream=FixtureStream -DSCContentFilter=FixtureFilter -DSCShareableContent=FixtureContent -o "$t/sck-fixture.o"
xcrun clang -Wno-deprecated-declarations -c "$p/av_video.m" -o "$t/sck-avvideo.o"
xcrun clang -fobjc-arc -I"$p" tests/integration/macos_sck_fixture.m "$t/sck-fixture.o" "$t/sck-avvideo.o" -framework ScreenCaptureKit -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework CoreGraphics -framework Foundation -framework CoreFoundation -o "$t/check-sck"
"$t/check-sck"
native="$p/bridge/Sources/DisplayNative"
xcrun clang -fobjc-arc -I"$native" -I"$native/include" tests/integration/macos_virtual_output_fixture.m -framework ColorSync -framework CoreGraphics -framework Foundation -o "$t/check-virtual"
"$t/check-virtual"
