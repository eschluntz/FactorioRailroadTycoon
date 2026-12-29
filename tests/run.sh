#!/bin/bash
# Runs the in-game test suite headless against the installed game.
#
#   tests/run.sh          full run: also checks nothing runs short of power over five and a half minutes
#                         before it goes on to the upgrades
#   tests/run.sh quick    go straight from the goods-flow checks to the upgrades
#   tests/run.sh render   no checks; save in-game screenshots of every site type to renders/,
#                         and of each kind that can grow at each level to renders/levels/
#                         (this one opens a game window for about a minute)
#
# The game runs with its own config, mods folder and save data under .test-data/,
# so it never touches your real saves or mod list and works while the game is open.
# Set FACTORIO to the game binary if it is not in the default Steam location.
# Set SEED to replay a particular map; every run prints the seed it used.
# Set SPACE_AGE=1 to run with Space Age, Quality and Elevated Rails switched on as well.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FACTORIO="${FACTORIO:-$HOME/Library/Application Support/Steam/steamapps/common/Factorio/factorio.app/Contents/MacOS/factorio}"
DATA="$ROOT/.test-data"
MODE="${1:-full}"

rm -rf "$DATA/mods" "$DATA/script-output" "$DATA/saves"
mkdir -p "$DATA/mods"
ln -s "$ROOT/railway-tycoon" "$DATA/mods/railway-tycoon"
ln -s "$ROOT/tests/railway-tycoon-tests" "$DATA/mods/railway-tycoon-tests"
EXPANSION=false
[ -n "${SPACE_AGE:-}" ] && EXPANSION=true
cat > "$DATA/mods/mod-list.json" <<EOF
{"mods": [
  {"name": "base", "enabled": true},
  {"name": "railway-tycoon", "enabled": true},
  {"name": "railway-tycoon-tests", "enabled": true},
  {"name": "elevated-rails", "enabled": $EXPANSION},
  {"name": "quality", "enabled": $EXPANSION},
  {"name": "space-age", "enabled": $EXPANSION}
]}
EOF
cat > "$DATA/config.ini" <<EOF
[path]
read-data=__PATH__system-read-data__
write-data=$DATA

[other]
enable-crash-log-uploading=false

[graphics]
full-screen=false
EOF

if [ "$MODE" = "render" ]; then
  # An empty marker mod tells the test mod to take screenshots instead of running checks.
  mkdir -p "$DATA/mods/railway-tycoon-render"
  cat > "$DATA/mods/railway-tycoon-render/info.json" <<'JSON'
{"name": "railway-tycoon-render", "version": "0.1.0", "title": "Railway Tycoon render marker",
 "author": "erik", "factorio_version": "2.1", "dependencies": ["base >= 2.1"]}
JSON
  # SteamAppId lets the Steam build start directly instead of asking Steam to relaunch it.
  SteamAppId=427520 "$FACTORIO" -c "$DATA/config.ini" --mod-directory "$DATA/mods" \
    --load-scenario base/freeplay --disable-audio > "$DATA/factorio.log" 2>&1 &
  game=$!
  for _ in $(seq 400); do
    [ -f "$DATA/script-output/railway-tycoon-render/done.txt" ] && break
    kill -0 $game 2>/dev/null || break
    sleep 1
  done
  kill $game 2>/dev/null
  sleep 2
  kill -9 $game 2>/dev/null
  mkdir -p "$ROOT/renders/levels"
  cp "$DATA/script-output/railway-tycoon-render/levels/"*.jpg "$ROOT/renders/levels/" 2>/dev/null
  if cp "$DATA/script-output/railway-tycoon-render/"*.jpg "$ROOT/renders/" 2>/dev/null; then
    echo "screenshots saved to renders/"
    exit 0
  fi
  echo "no screenshots were produced; see $DATA/factorio.log"
  exit 1
fi

"$FACTORIO" -c "$DATA/config.ini" --mod-directory "$DATA/mods" \
  --test-scenario base/freeplay --test-ticks 60000 --test-arg "$MODE" \
  ${SEED:+--map-gen-seed "$SEED"} \
  --disable-audio > "$DATA/factorio.log" 2>&1
code=$?

cat "$DATA/script-output/railway-tycoon-test.log" 2>/dev/null
if [ $code -ne 0 ]; then
  echo "--- game log (errors) ---"
  grep -iE -A12 "error|Test failed" "$DATA/factorio.log" | head -60
fi
exit $code
