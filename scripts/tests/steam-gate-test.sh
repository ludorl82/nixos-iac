#!/usr/bin/env bash
# Tests for scripts/steam-gate.sh, against a fake kubectl that plays a list of
# node readings, a fake systemctl that records what happened to Steam, and a
# fake pgrep that says a game runs while $ROOT/game exists.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/steamgate-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
is() { if [ "$2" = "$3" ]; then printf '  ok   %s\n' "$1"; pass=$((pass+1))
       else printf '  FAIL %s — wanted "%s", got "%s"\n' "$1" "$3" "$2"; failed=$((failed+1)); fi; }

mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
[ "$*" = "--user --machine=lea@ $3 --no-block steam-arcade.service" ] || echo "bad:$*" >> "$ROOT/steam"
echo "$3" >> "$ROOT/steam"
[ ! -e "$ROOT/no-session" ]
FAKE
printf '#!/usr/bin/env bash\n[ -e "$ROOT/game" ]\n' > "$ROOT/bin/pgrep"
# Each call plays the next file (one watch); after the last one the test ends.
# "game" and "nogame" change what pgrep says; "wait" lets a poll go by.
cat > "$ROOT/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
n=$(cat "$ROOT/calls"); echo $((n+1)) > "$ROOT/calls"
[ -e "$ROOT/watch-$n" ] || { : > "$ROOT/done"; sleep 5; exit 1; }
while IFS= read -r l; do
  case "$l" in
    game) : > "$ROOT/game" ;;
    nogame) sleep 0.3; rm -f "$ROOT/game" ;;
    wait) sleep 0.5 ;;
    *) echo "$l" ;;
  esac
done < "$ROOT/watch-$n"
FAKE
chmod +x "$ROOT/bin/"*
export ROOT

# play <reading...>: "/" ends a watch, as a lost API does
play() {
  local n=0 r pid
  rm -f "$ROOT"/watch-* "$ROOT/steam" "$ROOT/done" "$ROOT/game" "$ROOT/flag"
  echo 0 > "$ROOT/calls"; : > "$ROOT/watch-0"; : > "$ROOT/steam"
  for r in "$@"; do
    if [ "$r" = / ]; then n=$((n+1)); : > "$ROOT/watch-$n"; else echo "$r" >> "$ROOT/watch-$n"; fi
  done
  PATH="$ROOT/bin:$PATH" STEAM_GATE_RETRY_S=0 STEAM_GATE_GAME_POLL_S=0.1 STEAM_GATE_FLAG="$ROOT/flag" \
    bash -eu -o pipefail "$SCRIPTS/steam-gate.sh" arcade1 lea >/dev/null 2>"$ROOT/err" &
  pid=$!
  for _ in $(seq 1 80); do [ -e "$ROOT/done" ] && break; sleep 0.05; done
  sleep 0.1; kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  printf '%s%s' "$(paste -sd' ' "$ROOT/steam")" "$([ -e "$ROOT/flag" ] && echo ' +flag')"
}

is "never read: steam untouched, no flag"   "$(play)" ""
is "no game mode: closed, once"             "$(play '[dedicated]' '[dedicated]')" "stop"
is "no taint at all: closed"                "$(play '[]')" "stop"
is "game mode: started, once"               "$(play '[jeu dedicated]' '[dedicated jeu]')" "start +flag"
is "on, then off"                           "$(play '[dedicated jeu]' '[dedicated]')" "start stop"
is "another key that contains jeu"          "$(play '[jeudi]')" "stop"
is "API lost in game mode: stays"           "$(play '[jeu]' / / '[jeu]')" "start +flag"
is "game mode off while the API was lost"   "$(play '[jeu]' / '[dedicated]')" "start stop"
is "noise is not a reading"                 "$(play '[jeu]' 'error' '')" "start +flag"
is "off during a game: not closed"          "$(play '[jeu]' game '[dedicated]' wait)" "start"
is "off during a game: closed after it"     "$(play '[jeu]' game '[dedicated]' nogame wait)" "start stop"
is "back on during that wait: kept"         "$(play '[jeu]' game '[dedicated]' wait '[jeu]' nogame wait)" "start start +flag"
is "night, during a game: cut at once"       "$(play '[jeu]' game '[jeu]oui' '[dedicated]oui' wait)" "start stop"
is "night, no game: closed, once"            "$(play '[jeu]' '[dedicated]oui' '[dedicated]oui')" "start stop"
is "night, after a stop by hand: cut"        "$(play '[jeu]' game '[dedicated]' wait '[dedicated]oui' wait)" "start stop"
is "asked while still in game mode: waits"   "$(play '[jeu]' game '[jeu]oui' wait)" "start +flag"
is "the next evening, by hand: waits again"  "$(play '[dedicated]oui' '[jeu]' game '[dedicated]' wait)" "stop start"
is "game over while the API is lost"        "$(play '[jeu]' game '[dedicated]' nogame / /)" "start stop"
: > "$ROOT/no-session"
is "on before the session: flag is left"    "$(play '[jeu]' wait)" "start +flag"

printf '\n%s passed, %s failed\n' "$pass" "$failed"
[ "$failed" = 0 ]
