#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
: "${KOREADER_ROOT:?Set KOREADER_ROOT to the unzipped koreader/ directory}"
KOWISE_TMPDIR=$(mktemp -d)
export KOWISE_TMPDIR
trap 'rm -rf -- "$KOWISE_TMPDIR"' EXIT
luajit tests/run.lua
