#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
KOREADER_ROOT=$(cd "$KOREADER_ROOT" && pwd)
export KOREADER_ROOT
export KOREADER_APP="${KOREADER_APP:-$PWD/.preview/KOReader.app}"
./build.sh
payload="$PWD/dist/kowise.payload"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
unzip -q dist/kowise.koplugin.zip -d "$scratch"
export KOWISE_STARTER="$scratch/kowise.koplugin/kowise.json"
cp -R tests "$scratch/"
cp kowise.json.example "$scratch/"
cd "$scratch"
unset LUA_PATH
sh tests/run.sh
if [ "${KOWISE_TLS:-0}" = 1 ]; then
    # macOS strips DYLD_* when launching /bin/sh. Set the loader path here.
    if [ "$(uname -s)" = Darwin ] && [ -d "$KOREADER_APP/Contents/koreader/libs" ]; then
        export DYLD_LIBRARY_PATH="$KOREADER_APP/Contents/koreader/libs${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
        export LUA_CPATH="${LUA_CPATH:-$KOREADER_APP/Contents/koreader/common/?.so;;}"
    fi
    python3 tests/tls.py
    python3 tests/update.py "$payload"
fi
