#!/bin/sh
# Usage: ./run.sh --ascendancy Infernalist --skill Fireball [options]   (see --help)
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$HERE/../src/Launch.lua" ]; then DEF="$HERE/.."; else DEF="$HERE/../PathOfBuilding-PoE2"; fi
POB="${POB_DIR:-$DEF}"
export GA_CWD="$(pwd)"
cd "$POB/src" && exec luajit "$HERE/gear_optimizer.lua" "$@"
