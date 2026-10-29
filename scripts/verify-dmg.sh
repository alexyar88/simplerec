#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
image="${1:?Usage: verify-dmg.sh /path/to/SimpleRec.dmg}"
verify_dir="$(mktemp -d "$task_root/build/dmg-check.XXXXXX")"
mounted=false
cleanup() {
    if [[ "$mounted" == true ]]; then
        hdiutil detach "$verify_dir/mount" || return 1
    fi
    rm -rf "$verify_dir"
}
trap cleanup EXIT
hdiutil verify "$image"
mkdir "$verify_dir/mount"
hdiutil attach "$image" -readonly -nobrowse -noautoopen -mountpoint "$verify_dir/mount"
mounted=true
test -L "$verify_dir/mount/Applications"
[[ "$(readlink "$verify_dir/mount/Applications")" == /Applications ]]
test -f "$verify_dir/mount/.DS_Store"

# Check the app after copying it out, just as Finder installation does.
ditto "$verify_dir/mount/SimpleRec.app" "$verify_dir/installed/SimpleRec.app"
app="$verify_dir/installed/SimpleRec.app"
test -x "$app/Contents/MacOS/SimpleRec"
plutil -lint "$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
for architecture in arm64 x86_64; do
    lipo "$app/Contents/MacOS/SimpleRec" -verify_arch "$architecture"
done
hdiutil detach "$verify_dir/mount"
mounted=false
printf 'DMG installation verified for Apple Silicon and Intel.\n'
