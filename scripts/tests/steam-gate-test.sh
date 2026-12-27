#!/usr/bin/env bash
# Tests for scripts/steam-gate.sh, against a fake kubectl that plays a list of
# node readings and a fake nft that records what the gate became.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/steamgate-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
is() { if [ "$2" = "$3" ]; then printf '  ok   %s\n' "$1"; pass=$((pass+1))
       else printf '  FAIL %s — wanted "%s", got "%s"\n' "$1" "$3" "$2"; failed=$((failed+1)); fi; }

mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/nft" <<'FAKE'
#!/usr/bin/env bash
if grep -q 'dport { 27036, 27037 } drop'; then echo closed; else echo open; fi >> "$ROOT/gate"
FAKE
# Each call plays the next file (one watch), then the last one ends the test.
cat > "$ROOT/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
n=$(cat "$ROOT/calls"); echo $((n+1)) > "$ROOT/calls"
[ -e "$ROOT/watch-$n" ] || { : > "$ROOT/done"; sleep 5; exit 1; }
cat "$ROOT/watch-$n"
FAKE
chmod +x "$ROOT/bin/"*
export ROOT

# play <reading...>: "/" ends a watch, as a lost API does
play() {
  local n=0 r pid
  rm -f "$ROOT"/watch-* "$ROOT/gate" "$ROOT/done"; echo 0 > "$ROOT/calls"; : > "$ROOT/watch-0"
  for r in "$@"; do
    if [ "$r" = / ]; then n=$((n+1)); : > "$ROOT/watch-$n"; else echo "$r" >> "$ROOT/watch-$n"; fi
  done
  PATH="$ROOT/bin:$PATH" STEAM_GATE_RETRY_S=0 bash -eu -o pipefail "$SCRIPTS/steam-gate.sh" arcade1 >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 1 50); do [ -e "$ROOT/done" ] && break; sleep 0.1; done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  paste -sd' ' "$ROOT/gate"
}

is "never read: closed"                     "$(play)" "closed"
is "no game mode: closed, once"             "$(play '[dedicated]' '[dedicated]')" "closed"
is "no taint at all: closed"                "$(play '[]')" "closed"
is "game mode: open"                        "$(play '[jeu dedicated]')" "closed open"
is "game mode, order of the taints"         "$(play '[dedicated jeu]')" "closed open"
is "on, then off"                           "$(play '[dedicated jeu]' '[dedicated]')" "closed open closed"
is "another key that contains jeu"          "$(play '[jeudi]')" "closed"
is "API lost in game mode: stays open"      "$(play '[jeu]' / / '[jeu]')" "closed open"
is "game mode off while the API was lost"   "$(play '[jeu]' / '[dedicated]')" "closed open closed"
is "noise is not a reading"                 "$(play '[jeu]' 'error' '')" "closed open"

printf '\n%s passed, %s failed\n' "$pass" "$failed"
[ "$failed" = 0 ]
