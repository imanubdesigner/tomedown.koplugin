#!/usr/bin/env bash
# Runs the tomedown.koplugin test suite.
#   ./run.sh              uses `lua` from PATH
#   LUA=lua5.4 ./run.sh   to pick a specific interpreter (CI does this)
#   LUA=luajit ./run.sh   the interpreter KOReader actually ships
set -euo pipefail
cd "$(dirname "$0")"

if [ -n "${LUA:-}" ]; then
    :
elif command -v lua >/dev/null 2>&1; then
    LUA=lua
else
    for candidate in lua5.5 lua5.4 lua5.3; do
        if command -v "$candidate" >/dev/null 2>&1; then
            LUA=$candidate
            break
        fi
    done
fi
: "${LUA:=lua}"

PLUGIN="${TOMEDOWN_PLUGIN_DIR:-$(cd .. && pwd)}"
export TOMEDOWN_PLUGIN_DIR="$PLUGIN"

if [ ! -f "$PLUGIN/main.lua" ]; then
    echo "plugin not found: $PLUGIN" >&2
    exit 1
fi

mkdir -p kodata

echo "=== test_render"
"$LUA" test_render.lua
echo "=== test_merge"
"$LUA" test_merge.lua
echo "=== test_po"
"$LUA" test_po.lua
echo "=== test_i18n"
"$LUA" test_i18n.lua
echo "=== test_pubdate"
"$LUA" test_pubdate.lua
echo "=== test_metadata"
"$LUA" test_metadata.lua
echo "=== test_handwritten"
"$LUA" test_handwritten.lua
echo "=== test_konnotation"
"$LUA" test_konnotation.lua
echo "=== test_snapshot"
"$LUA" test_snapshot.lua
echo "=== test_qr_pairing"
"$LUA" test_qr_pairing.lua
echo "=== test_menu"
"$LUA" test_menu.lua
echo "=== test_main"
"$LUA" test_main.lua
echo "=== test_update"
"$LUA" test_update.lua

if command -v luac5.1 >/dev/null 2>&1; then
    echo "=== syntax check (luac5.1, the interpreter that runs on the Kindle)"
    for f in "$PLUGIN"/*.lua; do
        luac5.1 -p "$f"
    done
    echo "OK"
fi

if command -v luacheck >/dev/null 2>&1; then
    echo "=== lint (luacheck)"
    (cd "$PLUGIN" && luacheck -q .)
fi

echo "ALL GREEN"
