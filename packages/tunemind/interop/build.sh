#!/bin/sh
# Makes libtunemind-ai.dylib in the folder $1, for the processors in $ARCHS (this one without it), signed with $SIGN.
set -eu
here=$(CDPATH='' cd -P "$(dirname "$0")" && pwd)
to=${1:?a folder for the library}
mkdir -p "$to"
work=$(mktemp -d "${TMPDIR:-/tmp}/tunemind.XXXXXX")
trap 'rm -rf "$work"' EXIT
made=''
for arch in ${ARCHS:-$(uname -m)}; do
    xcrun swiftc -O -whole-module-optimization -parse-as-library -emit-library -module-name TunemindAI \
        -target "$arch-apple-macos14.0" -Xlinker -weak_framework -Xlinker FoundationModels \
        -Xlinker -install_name -Xlinker @rpath/libtunemind-ai.dylib "$here/ai.swift" -o "$work/$arch.dylib"
    made="$made $work/$arch.dylib"
done
# shellcheck disable=SC2086
/usr/bin/lipo -create $made -output "$work/libtunemind-ai.dylib"
/usr/bin/codesign --force --sign "${SIGN:--}" ${SIGN:+--options runtime --timestamp} "$work/libtunemind-ai.dylib"
mv -f "$work/libtunemind-ai.dylib" "$to/"
