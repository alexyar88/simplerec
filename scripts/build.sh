#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"
mkdir -p build/ModuleCache
export CLANG_MODULE_CACHE_PATH="$task_root/build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$task_root/build/ModuleCache"
swift build --disable-sandbox --scratch-path build/swift -c release --product SimpleRec
bin_dir="$(swift build --disable-sandbox --scratch-path build/swift -c release --show-bin-path)"
app="$task_root/build/SimpleRec.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/SimpleRec" "$app/Contents/MacOS/SimpleRec"
cp Resources/Info.plist "$app/Contents/Info.plist"
swift scripts/GenerateIcon.swift build/SimpleRec.iconset
iconutil -c icns build/SimpleRec.iconset -o "$app/Contents/Resources/SimpleRec.icns"
codesign --force --sign - --entitlements Resources/SimpleRec.entitlements "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
