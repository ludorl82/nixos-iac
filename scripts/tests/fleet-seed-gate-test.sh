#!/usr/bin/env bash
# Tests for fleet_denylist_clean of scripts/docs-and-drawings.sh: the gate a
# fleet seed passes before it is published. The function is cut out of the real
# script and run against made-up host maps: the real map (the router's and the
# NAS's names) is not in this repository, and the gate must refuse rather than
# pass when it cannot read one.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/seedgate-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
ok()  { printf '  ok   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n' "$*"; failed=$((failed+1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 — wanted '$3', got '$2'"; }

sed -n '/^fleet_denylist_clean() {/,/^}/p' "$SCRIPTS/docs-and-drawings.sh" > "$ROOT/gate.sh"
grep -q '^fleet_denylist_clean()' "$ROOT/gate.sh" || { echo "gate not found" >&2; exit 1; }
export LOG_PREFIX="seed-gate-test"
# shellcheck disable=SC1091
source "$ROOT/gate.sh"

cat > "$ROOT/map.env" <<'MAP'
HOST_MAP=(
  # a comment naming "ghost:ghost" is not an entry
  "gatebox:router" "Gatebox:Router"
  "diskbox:nas"
)
FLEET_ALIAS_EXTRA=(
  "aws:aws"
)
MAP
printf 'HOST_MAP=(\n)\n' > "$ROOT/empty.env"
echo '{"devices":[{"name":"router"},{"name":"aws","hostedBy":"bob"},{"name":"ghost"}]}' > "$ROOT/ok.json"
echo '{"devices":[{"name":"GateBox"}]}' > "$ROOT/name.json"
echo '{"devices":[{"name":"x","hostedBy":"diskbox"}]}' > "$ROOT/hosted.json"
echo '{"devices":[{"name":"x","note":"the gatebox of a programme"}]}' > "$ROOT/prose.json"
echo '{"devices":[{"name":"x","note":"2607:f8b0:4004::1"}]}' > "$ROOT/v6.json"
echo '{"devices":[{"name":"x","note":"aa:bb:cc:dd:ee:ff"}]}' > "$ROOT/mac.json"
echo '{"devices":[{"name":"x","note":"seen 2026-12-21T02:50:00Z on 172.16.10.65"}]}' > "$ROOT/date.json"

gate() { # gate <map or ""> <file> -> exit code
  ( export HOME="$ROOT/home" DIAGRAM_SYNC_HOME="$ROOT/nowhere" LAB_HOST_MAP="$1"
    fleet_denylist_clean "$ROOT/$2" >/dev/null 2>&1 ); echo $?
}

echo "== the seed gate"
is "a clean seed passes"                         "$(gate "$ROOT/map.env" ok.json)" 0
is "a real name as device name is refused"       "$(gate "$ROOT/map.env" name.json)" 1
is "a real name in hostedBy is refused"          "$(gate "$ROOT/map.env" hosted.json)" 1
is "the same word in prose is not a hostname"    "$(gate "$ROOT/map.env" prose.json)" 0
is "a global IPv6 address is refused"            "$(gate "$ROOT/map.env" v6.json)" 1
is "a MAC is refused"                            "$(gate "$ROOT/map.env" mac.json)" 1
is "a timestamp and a private IPv4 pass"         "$(gate "$ROOT/map.env" date.json)" 0
is "a map that names no host refuses"            "$(gate "$ROOT/empty.env" ok.json)" 1
is "no map at all refuses"                       "$(gate "" ok.json)" 1
mkdir -p "$ROOT/home/git/ludorl82/nixos-iac-private/scripts"
cp "$ROOT/map.env" "$ROOT/home/git/ludorl82/nixos-iac-private/scripts/host-map.env"
is "the map is found in the private clone"       "$(gate "" name.json)" 1
is "and a clean seed passes with it"             "$(gate "" ok.json)" 0

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" = 0 ]
