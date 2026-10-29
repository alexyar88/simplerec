#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"
app="$task_root/build/universal/SimpleRec.app"
image="$task_root/build/release/SimpleRec-macOS-universal.dmg"
python="${DMG_PYTHON:-python3}"
if [[ ! -x build/dmg-tools/bin/python ]]; then
    "$python" -c 'import sys; assert sys.version_info >= (3, 10), "DMG packaging needs Python 3.10+; set DMG_PYTHON to its path"'
    "$python" -m venv build/dmg-tools
fi
build/dmg-tools/bin/python -m pip install --disable-pip-version-check -r scripts/requirements-dmg.txt
mkdir -p build/release build/ModuleCache
CLANG_MODULE_CACHE_PATH="$task_root/build/ModuleCache" swift scripts/GenerateDMGBackground.swift build/dmg-background.tiff
build/dmg-tools/bin/dmgbuild -s scripts/dmg-settings.py \
    -D "app=$app" -D "background=$task_root/build/dmg-background.tiff" SimpleRec "$image"
./scripts/verify-dmg.sh "$image"
printf 'Release disk image: %s\n' "$image"
