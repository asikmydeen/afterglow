#!/bin/sh
set -eu

project_dir=$(CDPATH='' cd -P "$(dirname "$0")" && pwd)
cd "$project_dir"
mkdir -p dist
stage=$(mktemp -d "$project_dir/dist/.afterglow-build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM

bundle="$stage/Afterglow.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
krait build src/main.kr --cc-flags "macos/playback.m -framework AVFoundation -framework AudioToolbox -framework Foundation -framework ImageIO -framework CoreGraphics" -o "$bundle/Contents/MacOS/Afterglow"
cp macos/Info.plist "$bundle/Contents/Info.plist"
cp macos/Afterglow.icns "$bundle/Contents/Resources/Afterglow.icns"
/usr/bin/plutil -lint "$bundle/Contents/Info.plist" >/dev/null
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --strict "$bundle"

mkdir -p dist/Afterglow.app
/usr/bin/rsync -a --checksum --delete "$bundle/" dist/Afterglow.app/
/usr/bin/codesign --verify --strict dist/Afterglow.app
printf '%s\n' "$project_dir/dist/Afterglow.app"
