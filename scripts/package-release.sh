#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"

# Keep distribution builds separate from the locally installed/running app.
./scripts/build.sh --universal
app="$task_root/build/universal/SimpleRec.app"
release_dir="$task_root/build/release"
mkdir -p "$release_dir"

COPYFILE_DISABLE=1 ditto -c -k --keepParent --norsrc "$app" "$release_dir/SimpleRec-macOS-universal.zip"

# Validate the actual archive that people will download, including executable mode.
verify_dir="$(mktemp -d "$task_root/build/release-check.XXXXXX")"
trap 'rm -rf "$verify_dir"' EXIT
ditto -x -k "$release_dir/SimpleRec-macOS-universal.zip" "$verify_dir"
test -x "$verify_dir/SimpleRec.app/Contents/MacOS/SimpleRec"
plutil -lint "$verify_dir/SimpleRec.app/Contents/Info.plist"
codesign --verify --deep --strict "$verify_dir/SimpleRec.app"
for architecture in arm64 x86_64; do
    lipo "$verify_dir/SimpleRec.app/Contents/MacOS/SimpleRec" -verify_arch "$architecture"
done
./scripts/package-dmg.sh
(cd "$release_dir" && shasum -a 256 SimpleRec-macOS-universal.dmg SimpleRec-macOS-universal.zip > SHA256SUMS.txt)
(cd "$release_dir" && shasum -a 256 -c SHA256SUMS.txt)
printf 'Release archive: %s/SimpleRec-macOS-universal.zip\n' "$release_dir"
