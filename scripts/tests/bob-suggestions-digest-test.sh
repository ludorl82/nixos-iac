#!/usr/bin/env bash
# Tests for bob-suggestions-digest.sh: what makes it ONE digest a morning.
#
#   * nothing is sent before 7 h house time, and nothing twice the same day;
#   * only suggestions newer than the last digest are sent, oldest first;
#   * a failed send changes no state, so the next run tries again;
#   * nothing new: nothing sent, state untouched.
#
# The Worker and ntfy are both stubbed (SUGGESTIONS_JSON, DIGEST_SEND).
set -uo pipefail

JOB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bob-suggestions-digest.sh"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/suggest-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ko() { failed=$((failed + 1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else ko "$1 (got: $2, wanted: $3)"; fi; }

cat > "$ROOT/send" <<'SH'
#!/usr/bin/env bash
[ -e "$SENT_DIR/refuse" ] && exit 1
printf '%s\n' "$1" > "$SENT_DIR/title"; cp "$2" "$SENT_DIR/body"
SH
chmod +x "$ROOT/send"
cat > "$ROOT/list.json" <<'JSON'
{"suggestions":[
 {"t":"2026-12-22T03:00:00.000Z","text":"un  thème clair","page":"/blog/x/"},
 {"t":"2026-12-21T20:00:00.000Z","text":"plus de casts"},
 {"t":"2026-12-22T04:00:00.000Z","text":"un flux par auteur","page":"evil"}
]}
JSON

run() { # run <epoch> [args]
  local now="$1"; shift
  SENT_DIR="$ROOT" SUGGESTIONS_JSON="$ROOT/list.json" DIGEST_STATE="$ROOT/state" \
    DIGEST_SEND="$ROOT/send" DIGEST_NOW="$now" bash "$JOB" "$@" 2>&1
}
at() { TZ=America/Toronto date -d "$1" +%s; }

run "$(at '2026-12-22 05:30')" >/dev/null
check "before 7 h: nothing sent" "$([ -e "$ROOT/title" ] && echo sent || echo quiet)" quiet

touch "$ROOT/refuse"
run "$(at '2026-12-22 08:00')" >/dev/null
check "failed send: no state written" "$([ -e "$ROOT/state" ] && echo state || echo none)" none
rm "$ROOT/refuse"

run "$(at '2026-12-22 08:10')" >/dev/null
check "morning: title counts all three" "$(cat "$ROOT/title")" "Suggestions des visiteurs du site (3)"
check "oldest first, spaces folded, page kept only when a path" "$(cat "$ROOT/body")" "- plus de casts
- un thème clair (/blog/x/)
- un flux par auteur"
check "state: the day, then the newest timestamp" "$(cat "$ROOT/state")" "2026-12-22
2026-12-22T04:00:00.000Z"

rm "$ROOT/title" "$ROOT/body"
run "$(at '2026-12-22 15:00')" >/dev/null
check "same day: not sent again" "$([ -e "$ROOT/title" ] && echo sent || echo quiet)" quiet

run "$(at '2026-12-23 08:00')" >/dev/null
check "next morning, nothing new: quiet" "$([ -e "$ROOT/title" ] && echo sent || echo quiet)" quiet
check "nothing new: state untouched" "$(head -n 1 "$ROOT/state")" "2026-12-22"

python3 - "$ROOT/list.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["suggestions"].append({"t": "2026-12-23T01:00:00.000Z", "text": "un mode nuit"})
json.dump(d, open(sys.argv[1], "w"))
PY
run "$(at '2026-12-23 09:00')" >/dev/null
check "a new one the next day: only that one" "$(cat "$ROOT/body" 2>/dev/null)" "- un mode nuit"

before=$(cat "$ROOT/state")
run "$(at '2026-12-24 03:00')" --dry-run >/dev/null
check "dry run, at night: state untouched" "$(cat "$ROOT/state")" "$before"
rm -f "$ROOT/state"
check "dry run prints the digest whatever the hour" "$(run "$(at '2026-12-24 03:00')" --dry-run | head -n 1)" "Suggestions des visiteurs du site (4)"
check "dry run wrote no state" "$([ -e "$ROOT/state" ] && echo state || echo none)" none

echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
