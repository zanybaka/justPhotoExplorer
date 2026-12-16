#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-debug}"
APP="$ROOT/dist/justPhotoExplorer.app"
cd "$ROOT"
NATIVE="$ROOT/helper/vendor/native"
if [[ ! -x "$NATIVE/MacOS/PhotoLink" ]] || \
   [[ -n "$(find helper/native helper/package-helper.sh Sources/PhotoExplorerLink/LinkProtocol.swift -newer "$NATIVE/MacOS/PhotoLink" -print -quit)" ]]; then
    ./helper/package-helper.sh
fi
swift build -c "$CONFIG" --product justPhotoExplorer
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/justPhotoExplorer"

if [[ ! -x "$BIN" ]]; then
    echo "Не найден исполняемый файл: $BIN" >&2
    exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/justPhotoExplorer"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
for asset in designs.json artwork.json github.svg; do
    cp "$ROOT/Sources/PhotoExplorerApp/Assets/$asset" "$APP/Contents/Resources/"
done
printf 'APPL????' > "$APP/Contents/PkgInfo"

cp "$NATIVE/MacOS/PhotoLink" "$APP/Contents/MacOS/"
cp -R "$NATIVE/Frameworks" "$APP/Contents/"
cp -R "$NATIVE/licenses" "$APP/Contents/Resources/licenses"
cp -R "$ROOT/Resources/licenses/" "$APP/Contents/Resources/licenses/"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_LICENSES.md" "$APP/Contents/Resources/licenses/"

IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]] && security find-identity -v -p codesigning 2>/dev/null | grep -Fq "justPhotoExplorer Local Signing"; then
    IDENTITY="justPhotoExplorer Local Signing"
fi
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="-"
fi
echo "Подпись: $IDENTITY"
for child in "$APP/Contents/Frameworks/"*.dylib "$APP/Contents/MacOS/PhotoLink"; do
    codesign --force --sign "$IDENTITY" "$child"
done
codesign --force --sign "$IDENTITY" "$APP" >/dev/null 2>&1 || {
    echo "Не удалось подписать пакет identity «$IDENTITY»." >&2
    exit 1
}
codesign --verify --deep --strict "$APP"
"$APP/Contents/MacOS/PhotoLink" < /dev/null
echo "Подпись проверена"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo 0.1.0)"
ZIP="$ROOT/dist/justPhotoExplorer-${VERSION}.zip"
rm -f "$ZIP" "$ZIP.sha256"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
(cd "$ROOT/dist" && shasum -a 256 "${ZIP##*/}" > "${ZIP##*/}.sha256")
echo "Собрано: $APP"
echo "Архив: $ZIP"
