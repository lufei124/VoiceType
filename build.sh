#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
stage=$(mktemp -d "$PWD/build/compile.XXXXXXXX")
trap 'rm -r "$stage"' EXIT
app="$stage/VoiceType.app"
mkdir -p "$app/Contents/MacOS"
cp -X Info.plist "$app/Contents/Info.plist"
xcrun swiftc -target "$(uname -m)-apple-macos13.0" -O -file-prefix-map "$PWD=." \
    main.swift CaptionOverlay.swift AudioStream.swift Delivery.swift DoubaoASR.swift Onboarding.swift \
    -o "$app/Contents/MacOS/VoiceType"
# Ad-hoc only. No account, private signing certificate or speech credential is needed.
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
if [[ -e build/VoiceType.app ]]; then
    mv build/VoiceType.app "$stage/previous.app"
fi
mv "$app" build/VoiceType.app
echo "Built build/VoiceType.app ($(uname -m), ad-hoc)"
