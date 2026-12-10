#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: bash build_voice.sh <opus-source-directory> <new-build-directory>" >&2
  exit 2
fi

source_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
opus_dir="$(cd -- "$1" && pwd)"
mkdir -p -- "$2"
output_dir="$(cd -- "$2" && pwd)"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
target=arm64-apple-ios15.0

cmake -S "$opus_dir" -B "$output_dir/opus" \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DOPUS_BUILD_TESTING=OFF
cmake --build "$output_dir/opus" --config Release --target opus

opus_library="$output_dir/opus/libopus.a"
if [[ ! -f "$opus_library" ]]; then
  opus_library="$output_dir/opus/Release-iphoneos/libopus.a"
fi
test -f "$opus_library"
xcrun --sdk iphoneos clang -target "$target" -isysroot "$sdk" -O2 \
  -c "$source_dir/VoiceBootstrap.c" -o "$output_dir/VoiceBootstrap.o"
output="$output_dir/CDRTeamVoice.dylib"
xcrun --sdk iphoneos swiftc -target "$target" -sdk "$sdk" -swift-version 5 -O \
  -emit-library -module-name CDRTeamVoice -import-objc-header "$source_dir/OpusBridge.h" \
  -Xcc "-I$opus_dir/include" \
  -Xlinker -install_name -Xlinker @executable_path/Frameworks/CDRTeamVoice.dylib \
  "$source_dir/CDRTeamVoice.swift" "$output_dir/VoiceBootstrap.o" "$opus_library" -o "$output"
xcrun nm -gU "$output" > "$output_dir/exports.txt"
grep -q ' _CDRTeamVoiceStart$' "$output_dir/exports.txt"
xcrun vtool -show-build "$output"
printf '%s\n' "$output"
