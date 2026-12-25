#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
KOREADER_ROOT=$(cd "$KOREADER_ROOT" && pwd)
export KOREADER_ROOT
export KOREADER_APP="${KOREADER_APP:-$PWD/.preview/KOReader.app}"
./build.sh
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
    uv run --script tests/tls.py
fi
