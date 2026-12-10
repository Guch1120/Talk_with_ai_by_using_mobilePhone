#!/usr/bin/env bash
# Builds nyosegawa/speech.cpp (v0.15.0) as an iOS dynamic XCFramework for Irodori-TTS v5.
# Exports only `_speech_*` symbols (hiding internal ggml) so it coexists cleanly with
# LlamaFramework and HaruSpeechCpp.
set -euo pipefail

SPEECH_CPP_TAG="${SPEECH_CPP_TAG:-v0.15.0}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_XCFRAMEWORK="$ROOT/Packages/IrodoriSpeechCpp/IrodoriSpeechCpp.xcframework"

if [[ -d "$OUT_XCFRAMEWORK/ios-arm64/IrodoriSpeechCpp.framework" ]]; then
  echo "IrodoriSpeechCpp.xcframework already present at $OUT_XCFRAMEWORK (skipping build)"
  exit 0
fi

WORK="${RUNNER_TEMP:-/tmp}/irodori-speech-cpp-build"
SRC="$WORK/source"
BUILD="$WORK/iphoneos"
mkdir -p "$WORK"

if [[ ! -d "$SRC/.git" ]]; then
  git clone --depth 1 --single-branch --branch "$SPEECH_CPP_TAG" \
    --recurse-submodules --shallow-submodules \
    https://github.com/nyosegawa/speech.cpp.git "$SRC"
fi
git -C "$SRC" submodule update --init --depth 1

cmake -S "$SRC" -B "$BUILD" -G Ninja \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
  -DCMAKE_BUILD_TYPE=Release \
  -DGGML_NATIVE=OFF \
  -DGGML_OPENMP=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_METAL_TARGET_OS=ios \
  -DGGML_BLAS=OFF \
  -DGGML_ACCELERATE=ON

JOBS="${IRODORI_BUILD_JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
cmake --build "$BUILD" --target speech -j "$JOBS"

FRAMEWORK="$BUILD/IrodoriSpeechCpp.framework"
rm -rf "$FRAMEWORK"
mkdir -p "$FRAMEWORK/Headers" "$FRAMEWORK/Modules"

DYLIB_PATH="$(find "$BUILD" -maxdepth 2 -name 'libspeech*.dylib' -type f | head -n 1)"
if [[ -z "$DYLIB_PATH" ]]; then
  echo "Error: libspeech*.dylib not found in $BUILD" >&2
  exit 1
fi

cp -pL "$DYLIB_PATH" "$FRAMEWORK/IrodoriSpeechCpp"
install_name_tool -id '@rpath/IrodoriSpeechCpp.framework/IrodoriSpeechCpp' "$FRAMEWORK/IrodoriSpeechCpp"
cp "$SRC/include/speech.h" "$FRAMEWORK/Headers/speech.h"

cat >"$FRAMEWORK/Headers/IrodoriSpeechCpp.h" <<'HEADER'
#include "speech.h"
HEADER

cat >"$FRAMEWORK/Modules/module.modulemap" <<'MODULE'
framework module IrodoriSpeechCpp {
    umbrella header "IrodoriSpeechCpp.h"
    export *
}
MODULE

VERSION="${SPEECH_CPP_TAG#v}"
cat >"$FRAMEWORK/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>jp.localai.talkwithai.irodorispeechcpp</string>
<key>CFBundleExecutable</key><string>IrodoriSpeechCpp</string>
<key>CFBundleName</key><string>IrodoriSpeechCpp</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>${VERSION}</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>18.0</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
</dict></plist>
PLIST

rm -rf "$OUT_XCFRAMEWORK"
mkdir -p "$(dirname "$OUT_XCFRAMEWORK")"
xcodebuild -create-xcframework -framework "$FRAMEWORK" -output "$OUT_XCFRAMEWORK"
echo "Built $OUT_XCFRAMEWORK successfully"
