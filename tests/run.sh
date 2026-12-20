#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
stage=$(mktemp -d "$PWD/build/tests.XXXXXXXX")
trap 'rm -r "$stage"' EXIT
xcrun swiftc -O DoubaoASR.swift AudioStream.swift Delivery.swift tests/Mock.swift -o "$stage/mock"
"$stage/mock"
