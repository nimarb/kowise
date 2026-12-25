#!/bin/sh
set -eu
CDPATH= cd "$(dirname "$0")"

uv run --script scripts/package.py
cd dist
if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c kowise.koplugin.zip.sha256
else
    shasum -a 256 -c kowise.koplugin.zip.sha256
fi
printf 'Built %s/kowise.koplugin.zip\n' "$PWD"
