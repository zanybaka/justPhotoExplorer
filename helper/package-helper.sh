#!/usr/bin/env bash
set -euo pipefail

# Собирает встроенный Python и pymobiledevice3 в helper/vendor.
# Версии зафиксированы; архив проверяется по SHA-256.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/helper/vendor"
PY_VERSION="3.13.18"
PY_RELEASE="20261211"
PY_ARCHIVE="cpython-${PY_VERSION}+${PY_RELEASE}-aarch64-apple-darwin-install_only.tar.gz"
PY_URL="https://github.com/astral-sh/python-build-standalone/releases/download/${PY_RELEASE}/${PY_ARCHIVE//+/%2B}"
PY_SHA256="137a78fae17e63f1e099bb4efb721bcdd71325ad56bb2d548611a641e794f26f"
PMD_VERSION="11.75.0"

mkdir -p "$VENDOR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [[ ! -x "$VENDOR/python/bin/python3" ]]; then
    echo "Скачиваю Python ${PY_VERSION}…"
    curl -fL --retry 3 -o "$TMP/python.tar.gz" "$PY_URL"
    echo "${PY_SHA256}  $TMP/python.tar.gz" | shasum -a 256 -c -
    tar -xzf "$TMP/python.tar.gz" -C "$VENDOR"
fi

# Архив распаковывается в vendor/python.
if [[ ! -x "$VENDOR/python/bin/python3" ]]; then
    # На случай, если tar распаковался иначе.
    found="$(find "$VENDOR" -maxdepth 3 -type f -name python3 -perm -111 | head -1)"
    if [[ -z "$found" ]]; then
        echo "Не найден интерпретатор после распаковки" >&2
        exit 1
    fi
    mkdir -p "$VENDOR/python/bin"
    cp "$found" "$VENDOR/python/bin/python3"
fi

"$VENDOR/python/bin/python3" -m ensurepip --upgrade >/dev/null 2>&1 || true
if [[ -f "$ROOT/helper/requirements.txt" ]]; then
    "$VENDOR/python/bin/python3" -m pip install --quiet --no-warn-script-location \
        -r "$ROOT/helper/requirements.txt"
else
    "$VENDOR/python/bin/python3" -m pip install --quiet --no-warn-script-location \
        "pymobiledevice3==${PMD_VERSION}"
fi
"$VENDOR/python/bin/python3" - <<'PY'
from pymobiledevice3.services.afc import AfcService
from pymobiledevice3.lockdown import create_using_usbmux
print("pymobiledevice3 готов")
PY

find "$VENDOR/python" -type d -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null || true
echo "Встроенный Python: $VENDOR/python"
