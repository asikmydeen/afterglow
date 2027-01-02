#!/bin/sh
# Builds dist/Afterglow.app and prints its path. What is in it comes from [app] in saanru.toml.
set -eu

usage() {
    cat <<'EOF'
usage: ./build-app.sh [--universal] [--sign IDENTITY [--notarize PROFILE]]

  --universal          build for Apple silicon and Intel
  --sign IDENTITY      sign with this certificate and the hardened runtime
  --notarize PROFILE   have Apple notarize it, with a profile of notarytool

Without --sign the app gets an ad-hoc signature, which needs no certificate.
docs/releasing.md explains the certificate and the profile.
EOF
}

refuse() {
    printf 'build-app.sh: %s\n' "$1" >&2
    usage >&2
    exit 2
}

universal='' identity='' profile=''
while [ "$#" -gt 0 ]; do
    case "$1" in
        --universal) universal=1 ;;
        --sign | --notarize)
            [ -n "${2:-}" ] || refuse "$1 needs a value"
            if [ "$1" = --sign ]; then identity=$2; else profile=$2; fi
            shift
            ;;
        -h | --help) usage; exit 0 ;;
        *) refuse "unknown argument: $1" ;;
    esac
    shift
done

project_dir=$(CDPATH='' cd -P "$(dirname "$0")" && pwd)
cd "$project_dir"

# Only the path goes to stdout.
saanru install >&2
ARCHS="${universal:+arm64 x86_64}" SIGN="$identity" packages/tunemind/interop/build.sh resources/ai >&2
saanru bundle -o dist ${universal:+--universal} ${identity:+--sign "$identity"} ${profile:+--notarize "$profile"} >&2
printf '%s\n' "$project_dir/dist/Afterglow.app"
