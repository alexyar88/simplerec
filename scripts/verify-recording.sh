#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"
mkdir -p build/ModuleCache
export CLANG_MODULE_CACHE_PATH="$task_root/build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$task_root/build/ModuleCache"
swift test --disable-sandbox --scratch-path build/swift
swift build --disable-sandbox --scratch-path build/swift --product RecordingSmoke
bin_dir="$(swift build --disable-sandbox --scratch-path build/swift --show-bin-path)"
run_folder="$task_root/build/verification/$(date +%Y%m%d-%H%M%S)"
"$bin_dir/RecordingSmoke" "$run_folder/landscape" --seconds 12 --1080
"$bin_dir/RecordingSmoke" "$run_folder/portrait" --seconds 12 --1080 --portrait
"$bin_dir/RecordingSmoke" "$run_folder/realtime" --seconds 12 --1080 --realtime
"$bin_dir/RecordingSmoke" "$run_folder/silent" --seconds 4 --silent
"$bin_dir/RecordingSmoke" "$run_folder/interrupted" --seconds 16 --crash
"$bin_dir/RecordingSmoke" "$run_folder/interrupted" --recover
if [[ "${1:-}" == "--long" ]]; then
    "$bin_dir/RecordingSmoke" "$run_folder/long" --seconds 2400
fi
printf 'Verification files: %s\n' "$run_folder"
