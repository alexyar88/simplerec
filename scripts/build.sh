#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"
mkdir -p build/ModuleCache
export CLANG_MODULE_CACHE_PATH="$task_root/build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$task_root/build/ModuleCache"
build_args=(--disable-sandbox --scratch-path build/swift -c release)
app="$task_root/build/SimpleRec.app"
case "${1:-}" in
    "") ;;
    --universal)
        build_args=(--disable-sandbox --scratch-path build/swift-universal -c release --arch arm64 --arch x86_64)
        app="$task_root/build/universal/SimpleRec.app"
        ;;
    *) printf 'Usage: %s [--universal]\n' "$0" >&2; exit 2 ;;
esac
swift build "${build_args[@]}" --product SimpleRec
bin_dir="$(swift build "${build_args[@]}" --show-bin-path)"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/SimpleRec" "$app/Contents/MacOS/SimpleRec"
cp Resources/Info.plist "$app/Contents/Info.plist"
if [[ -n "${APP_BUILD_NUMBER:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD_NUMBER" "$app/Contents/Info.plist"
fi
plutil -lint "$app/Contents/Info.plist"
swift scripts/GenerateIcon.swift build/SimpleRec.iconset
iconutil -c icns build/SimpleRec.iconset -o "$app/Contents/Resources/SimpleRec.icns"
codesign --force --sign - --entitlements Resources/SimpleRec.entitlements "$app"
codesign --verify --deep --strict "$app"
if [[ "${1:-}" == "--universal" ]]; then
    for architecture in arm64 x86_64; do
        lipo "$app/Contents/MacOS/SimpleRec" -verify_arch "$architecture"
    done
fi
printf '%s\n' "$app"
