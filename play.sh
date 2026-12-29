#!/bin/bash
# Starts Factorio with only Railway Tycoon enabled, straight into a new freeplay game.
#
#   ./play.sh         new freeplay game with default map settings
#   ./play.sh menu    main menu instead, to pick map settings or load a save
#
# The game uses a mods folder of its own (.play-mods/), so your normal mod list and
# the mods in it are left exactly as they are. Saves and game settings are shared.
# Set FACTORIO to the game binary if it is not in the default Steam location.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
FACTORIO="${FACTORIO:-$HOME/Library/Application Support/Steam/steamapps/common/Factorio/factorio.app/Contents/MacOS/factorio}"
MODS="$ROOT/.play-mods"

mkdir -p "$MODS"
ln -sfn "$ROOT/railway-tycoon" "$MODS/railway-tycoon"
cat > "$MODS/mod-list.json" <<'EOF'
{"mods": [
  {"name": "base", "enabled": true},
  {"name": "railway-tycoon", "enabled": true},
  {"name": "elevated-rails", "enabled": false},
  {"name": "quality", "enabled": false},
  {"name": "space-age", "enabled": false}
]}
EOF

# SteamAppId lets the Steam build start directly instead of asking Steam to relaunch it.
export SteamAppId=427520
if [ "${1:-}" = "menu" ]; then
  exec "$FACTORIO" --mod-directory "$MODS"
fi
exec "$FACTORIO" --mod-directory "$MODS" --load-scenario base/freeplay
