#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"

: "${GITHUB_REPOSITORY:?Run this script in GitHub Actions}"
: "${GITHUB_SHA:?Missing commit SHA}"
: "${GITHUB_RUN_NUMBER:?Missing workflow run number}"
: "${GH_TOKEN:?Missing GitHub token}"
[[ "${GITHUB_REF:-}" == refs/heads/main ]] || { echo 'Releases are only published from main.' >&2; exit 1; }

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
tag="v${version}-build.${GITHUB_RUN_NUMBER}"
release_url="https://github.com/$GITHUB_REPOSITORY/releases/tag/$tag"
notes="$task_root/build/release-notes.md"
export RELEASE_TAG="$tag" RELEASE_VERSION="$version"
python3 - <<'PY'
import os
from pathlib import Path
repo = os.environ['GITHUB_REPOSITORY']
sha = os.environ['GITHUB_SHA']
tag = os.environ['RELEASE_TAG']
download = f'https://github.com/{repo}/releases/download/{tag}/SimpleRec-macOS-universal.dmg'
Path('build/release-notes.md').write_text(f'''## Скачать SimpleRec

**[Скачать DMG для macOS]({download})** · macOS 14 и новее · один образ для Apple Silicon и Intel.

### Установка

1. Скачайте и откройте `SimpleRec-macOS-universal.dmg` из Assets ниже.
2. Перетащите значок SimpleRec на «Applications / Программы» в окне образа. После копирования извлеките образ и откройте SimpleRec из «Программ».
3. Если macOS заблокирует первый запуск: после попытки открытия перейдите в «Системные настройки → Конфиденциальность и безопасность» и нажмите «Всё равно открыть» для SimpleRec. Приложение имеет ad-hoc подпись, без Developer ID и нотариализации Apple. [Инструкция Apple](https://support.apple.com/102445).
4. При включении камеры разрешите доступ к камере и микрофону. Видео сохраняются локально.

Xcode и сборка исходников для установки не нужны. В DMG уже есть обе архитектуры; macOS автоматически выбирает нужную. ZIP оставлен как альтернативный способ установки. `Source code` в Assets — исходники. Репозиторий закрытый: для скачивания нужен доступ к нему.

### Проверки сборки

Перед публикацией выполняются XCTest, синтетическая запись MP4 и восстановление после аварии, проверки поворота кадра, универсальная Release-сборка, проверка ZIP, монтирование DMG и проверка подписи приложения после копирования из образа. Контрольные суммы DMG и ZIP — в `SHA256SUMS.txt`.

Версия **{os.environ['RELEASE_VERSION']}**, сборка **{os.environ['GITHUB_RUN_NUMBER']}**. Исходный коммит: [{sha[:7]}](https://github.com/{repo}/commit/{sha}).
''', encoding='utf-8')
PY

# Rerunning a completed workflow must not replace a published download.
if gh release view "$tag" --repo "$GITHUB_REPOSITORY" --json isDraft > build/existing-release.json 2>/dev/null; then
    if [[ "$(python3 -c 'import json; print(json.load(open("build/existing-release.json"))["isDraft"])')" == False ]]; then
        printf 'Release already published: %s\n' "$release_url"
        exit 0
    fi
else
    gh release create "$tag" --repo "$GITHUB_REPOSITORY" --target "$GITHUB_SHA" \
        --title "SimpleRec $version · сборка $GITHUB_RUN_NUMBER" --notes-file "$notes" --draft
fi

# Publish only after all files have been uploaded; an interrupted run leaves a draft.
gh release upload "$tag" build/release/SimpleRec-macOS-universal.dmg \
    build/release/SimpleRec-macOS-universal.zip build/release/SHA256SUMS.txt \
    --repo "$GITHUB_REPOSITORY" --clobber
latest=false
if [[ "$(gh api "repos/$GITHUB_REPOSITORY/commits/main" --jq .sha)" == "$GITHUB_SHA" ]]; then
    latest=true
fi
gh release edit "$tag" --repo "$GITHUB_REPOSITORY" --draft=false --latest="$latest" --notes-file "$notes"
printf 'Release: %s\n' "$release_url"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '### SimpleRec готов к скачиванию\n\n[Открыть релиз](%s)\n' "$release_url" >> "$GITHUB_STEP_SUMMARY"
fi
