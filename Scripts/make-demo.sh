#!/bin/bash
# Regenerates docs/demo-light.gif and docs/demo-dark.gif, the animations in the README.
#
# The frames are drawn off screen from staged apps and devices (see
# Sources/Faderbar/Demo.swift), so the result does not depend on what is running.
# Needs gifski: brew install gifski
set -euo pipefail

cd "$(dirname "$0")/.."

command -v gifski >/dev/null || { echo "gifski not found. Install it with: brew install gifski" >&2; exit 1; }

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Faderbar"
FRAMES="$(mktemp -d)"
trap 'rm -rf "$FRAMES"' EXIT

"$BIN" --demo "$FRAMES/light" -AppleLanguages "(en)"
"$BIN" --demo "$FRAMES/dark" --dark -AppleLanguages "(en)"

mkdir -p docs
for appearance in light dark; do
    gifski --quiet --fps 25 --width 588 --quality 90 \
        -o "docs/demo-$appearance.gif" "$FRAMES/$appearance"/frame-*.png
    echo "Wrote docs/demo-$appearance.gif"
done
