#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
stage=$(mktemp -d "$PWD/build/overlay.XXXXXXXX")
trap 'rm -r "$stage"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macos13.0" -O CaptionOverlay.swift tests/Overlay.swift -o "$stage/OverlayTest"
"$stage/OverlayTest"
