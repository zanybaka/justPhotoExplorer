#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-debug}"
APP="$ROOT/dist/justPhotoExplorer.app"
cd "$ROOT"
if [[ ! -x "$ROOT/helper/vendor/python/bin/python3" ]]; then
    echo "Сначала выполните ./helper/package-helper.sh для сборки программы связи с iPhone." >&2
    exit 1
fi
swift build -c "$CONFIG" --product justPhotoExplorer
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/justPhotoExplorer"

if [[ ! -x "$BIN" ]]; then
    echo "Не найден исполняемый файл: $BIN" >&2
    exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/helper"
cp "$BIN" "$APP/Contents/MacOS/justPhotoExplorer"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
for asset in designs.json artwork.json github.svg; do
    cp "$ROOT/Sources/PhotoExplorerApp/Assets/$asset" "$APP/Contents/Resources/"
done
printf 'APPL????' > "$APP/Contents/PkgInfo"

cp -R "$ROOT/helper/vendor/python" "$APP/Contents/Resources/helper/python"
cp "$ROOT/helper/iphone_link.py" "$APP/Contents/Resources/helper/iphone_link.py"
cp -R "$ROOT/Resources/licenses" "$APP/Contents/Resources/licenses"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_LICENSES.md" "$APP/Contents/Resources/licenses/"

find "$APP" -type d -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null || true
IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]] && security find-identity -v -p codesigning 2>/dev/null | grep -Fq "justPhotoExplorer Local Signing"; then
    IDENTITY="justPhotoExplorer Local Signing"
fi
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="-"
fi
echo "Подпись: $IDENTITY"
codesign --force --deep --sign "$IDENTITY" "$APP" >/dev/null 2>&1 || {
    echo "Не удалось подписать пакет identity «$IDENTITY»." >&2
    exit 1
}
codesign --verify --deep --strict "$APP"
echo "Подпись проверена"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo 0.1.0)"
ZIP="$ROOT/dist/justPhotoExplorer-${VERSION}.zip"
rm -f "$ZIP" "$ZIP.sha256"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
(cd "$ROOT/dist" && shasum -a 256 "${ZIP##*/}" > "${ZIP##*/}.sha256")
echo "Собрано: $APP"
echo "Архив: $ZIP"
