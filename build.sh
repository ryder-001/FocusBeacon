#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
dest="${1:-$PWD/build}"
bundle="$dest/焦点灯.app"
if [[ -e "$bundle" ]]; then
    echo "已有应用，保留原件，请指定新的构建目录。" >&2
    exit 1
fi
mkdir -p "$dest"
scratch=$(mktemp -d "$dest/build.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
app="$scratch/焦点灯.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
plutil -lint "$app/Contents/Info.plist"
swift Tools/Icon.swift "$scratch/AppIcon.iconset"
iconutil -c icns "$scratch/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
swiftc -O -target "$(uname -m)-apple-macosx14.0" ./*.swift -o "$app/Contents/MacOS/FocusBeacon"
swiftc -O -target "$(uname -m)-apple-macosx14.0" UpdateCore.swift Tools/UpdateInstaller.swift -o "$app/Contents/MacOS/UpdateInstaller"
codesign --force --sign - "$app/Contents/MacOS/UpdateInstaller"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
mv "$app" "$bundle"
echo "$bundle"
