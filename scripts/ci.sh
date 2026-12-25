#!/bin/bash
# Linux x86_64. Use the Kindle release's Lua sources and matching native host modules.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

download() {
    local file=$1 digest=$2
    curl --fail --silent --show-error --location --proto '=https' --retry 3 \
        "https://github.com/koreader/koreader/releases/download/v2026.07.1/$file" -o "$work/$file"
    printf '%s  %s\n' "$digest" "$work/$file" | sha256sum --check
}

kindle=koreader-kindle-v2026.07.1.zip
linux=koreader-linux-x86_64-v2026.07.1.tar.xz
download "$kindle" 1fa9cc2784ffa42eaa309445d4e81661f825614c9c32349554fed6e4c8757a1d
download "$linux" 299aadb28147a25e9432ced1214ea444a4184393b5ae97cf42402c8a61b1a1b0
unzip -q "$work/$kindle" -d "$work"
tar -xJf "$work/$linux" -C "$work"

host=$work/lib/koreader
# The test binding loads libsqlite3.so by name. Use KOReader's bundled build.
ln -s libsqlite3.so.0 "$host/libs/libsqlite3.so"
export PATH="$host:$PATH" LD_LIBRARY_PATH="$host/libs"
export LUA_CPATH="$host/common/?.so;;" KOREADER_ROOT="$work/koreader"
KOWISE_TLS=1 KOWISE_STRESS=1 sh tests/package.sh
unzip -q dist/kowise.koplugin.zip -d "$work"
if [[ -n "${RELEASE_TAG:-}" ]]; then
    (cd "$work" && luajit -e 'assert("v"..dofile("kowise.koplugin/_meta.lua").version==os.getenv("RELEASE_TAG"),"Tag does not match packaged version")')
fi
cd "$host"
luajit "$repo/tests/resize.lua" "$work" "$work"
