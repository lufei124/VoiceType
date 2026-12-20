#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
stage=$(mktemp -d "$PWD/build/image.XXXXXXXX")
trap 'rm -r "$stage"' EXIT
mkdir "$stage/volume"
cp -RX build/VoiceType.app "$stage/volume/"
ln -s /Applications "$stage/volume/Applications"
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
name="VoiceType-$version-$(uname -m).dmg"
hdiutil create -fs HFS+ -volname VoiceType -srcfolder "$stage/volume" -format UDZO "$stage/$name"
hdiutil verify "$stage/$name"
mv "$stage/$name" "build/$name"
shasum -a 256 "build/$name"
