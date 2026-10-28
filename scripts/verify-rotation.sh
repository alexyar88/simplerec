#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"
mkdir -p build/ModuleCache
export CLANG_MODULE_CACHE_PATH="$task_root/build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$task_root/build/ModuleCache"
swift build --disable-sandbox --scratch-path build/swift --product RecordingSmoke
bin_dir="$(swift build --disable-sandbox --scratch-path build/swift --show-bin-path)"
run_folder="$task_root/build/rotation-verification/$(date +%Y%m%d-%H%M%S)"
"$bin_dir/RecordingSmoke" "$run_folder/0" --seconds 2 --1080 --rotation 0 --pattern
"$bin_dir/RecordingSmoke" "$run_folder/90" --seconds 2 --1080 --portrait --rotation 90 --pattern
"$bin_dir/RecordingSmoke" "$run_folder/180" --seconds 2 --1080 --rotation 180 --pattern
"$bin_dir/RecordingSmoke" "$run_folder/270" --seconds 2 --1080 --portrait --rotation 270 --pattern
"$bin_dir/RecordingSmoke" "$run_folder/90-mirrored" --seconds 2 --1080 --portrait --rotation 90 --mirror --pattern
printf 'Rotation verification files: %s\n' "$run_folder"
