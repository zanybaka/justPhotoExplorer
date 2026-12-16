#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ -n "${PHOTO_WINDOW_SNAPSHOTS:-}" ]]; then
    # Для съёмки окон тестам нужен общий графический сеанс.
    swift test
else
    swift test --parallel
fi
python3 -m unittest discover -s helper/tests -v
