#!/bin/sh
set -eu

python3 scripts/backlog-index-guard.py check
case "$(uname -s)" in
    Darwin) exec ./scripts/test.sh ;;
    Linux)
        echo "AppKit requires macOS. GitHub Actions runs the Swift tests on macOS."
        exec python3 -m unittest discover -s helper/tests -v
        ;;
    *) echo "Unsupported platform for project checks" >&2; exit 1 ;;
esac
