#!/bin/sh
# macOS development launcher. Keep KOReader settings outside the app bundle.
set -eu
CDPATH= cd "$(dirname "$0")"
app=${KOREADER_APP:-"$PWD/.preview/KOReader.app"}
if [ ! -x "$app/Contents/MacOS/koreader" ] && [ -z "${KOREADER_APP:-}" ]; then
    app=/Applications/KOReader.app
fi
if [ ! -x "$app/Contents/MacOS/koreader" ]; then
    echo "Place the macOS KOReader.app in .preview/ or set KOREADER_APP to its path." >&2
    exit 1
fi

umask 077
mkdir -p .preview
case "${1:-}" in
    "") KO_HOME="$PWD/.preview/profile-v1" ;;
    --fresh) KO_HOME=$(mktemp -d "$PWD/.preview/demo.XXXXXX") ;;
    *) echo "Usage: ./preview.command [--fresh]" >&2; exit 1 ;;
esac
export KO_HOME
export KOWISE_PREVIEW="$KO_HOME"
export EMULATE_READER_W=${EMULATE_READER_W:-560}
export EMULATE_READER_H=${EMULATE_READER_H:-744}
unset LUA_PATH LUA_CPATH
mkdir -p "$KO_HOME/patches" "$KO_HOME/plugins" "$KO_HOME/books"
./build.sh
unzip -oq dist/kowise.koplugin.zip -d "$KO_HOME/plugins"
cp scripts/preview.lua "$KO_HOME/patches/2-kowise-preview.lua"
if [ ! -f "$KO_HOME/settings.reader.lua" ]; then
    printf '%s\n' 'return {color_rendering=false, language="en", quickstart_shown_version=2026070000}' > "$KO_HOME/settings.reader.lua"
fi
echo "Kowise preview with sample articles only. Profile: $KO_HOME"
exec "$app/Contents/MacOS/koreader" "$KO_HOME/books"
