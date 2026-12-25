#!/usr/bin/env bash
# alert-format.py: the ntfy body of the night jobs, laid out for a phone.
# Fed the real summary lines of 2026-12-25, the morning the wall of text was
# reported unreadable.
set -uo pipefail
F="$(cd "$(dirname "$0")/.." && pwd)/alert-format.py"
pass=0; failed=0
ok()  { pass=$((pass + 1)); echo "  ok   $1"; }
bad() { failed=$((failed + 1)); echo "  FAIL $1"; }
has()  { grep -qF -- "$2" <<<"$out" && ok "$1" || { bad "$1"; echo "$out" | sed 's/^/       | /'; }; }
hasnt(){ grep -qF -- "$2" <<<"$out" && { bad "$1"; echo "$out" | sed 's/^/       | /'; } || ok "$1"; }
fmt() { printf '%s\n' "$@" | python3 -I "$F"; }

echo "A: the reconciliation, its counters and the generated tables"
out=$(fmt \
  "A: current-state.md reconciled (efad830, full) — judged=1261 sent=1250 round=1 traces=/state/night/run-A" \
  "placement: 8 VMs on 4/4 vmHosts (coquille on vega, robin on stella, win11 on stella, worker3 on stella)" \
  "k3s: unchanged; hotes: regenerated (17 hosts ; changed: worker5, luna ; arcade1: OS not read, kept; arcade2: OS not read, kept); lan: unchanged; charges: regenerated (51 workloads ; changed: a/a, b/b, c/c, d/d, e/e, f/f, g/g, h/h), 1a2b3c4")
has   "the letter prefix is gone"              "• current-state.md reconciled (efad830, full)"
hasnt "no counters on the item line"           "full) — judged"
has   "the counters come last, on their line"  "mesures : judged=1261 sent=1250 round=1"
has   "the traces path has its own line"       "traces : /state/night/run-A"
has   "a parenthesis with ; is unfolded"       "• hotes: regenerated"
has   "one indented line per part"             "    arcade2: OS not read, kept"
has   "a ; inside a parenthesis does not split the item" "    changed: worker5, luna"
has   "a long list is cut, with a count"       "    changed: a/a, b/b, c/c, d/d, e/e, +3 autres"
has   "the tables' commit is said apart"       "• tables : commit 1a2b3c4"
has   "the unchanged tables share one line"    "• sans changement : k3s, lan"
[ "$(grep -c '' <<<"$out")" -ge 12 ] && ok "one item per line" || bad "one item per line"

echo "F: the doubled prefixes"
out=$(fmt "F: check-answerable: 6 kept (0 unverified), 0 dropped as dead ends" \
  "F curated: check-answerable: 2 kept (0 unverified), 0 dropped as dead ends" \
  "pushed (d3eeb9c)" \
  "main: left alone (dev carries other work: AGENTS.md scripts/build-bob-vectors.mjs )")
has   "F: is dropped"            "• check-answerable: 6 kept (0 unverified), 0 dropped as dead ends"
has   "« F curated » keeps its word" "• curated: check-answerable: 2 kept"
has   "a long parenthesis is unfolded" "    dev carries other work: AGENTS.md scripts/build-bob-vectors.mjs"

echo "a failure goes first"
out=$(fmt "B: architecture already matched the topology" "index: bob-vectors.json refreshed" \
  "B/D: FAILED build — deliverables saved to /rescue/x.patch")
[ "$(head -1 <<<"$out")" = "❌ FAILED build — deliverables saved to /rescue/x.patch" ] \
  && ok "marked, on the first line, with where the work was saved" || { bad "failure first"; echo "$out"; }
has   "the rest follows" "• index: bob-vectors.json refreshed"

echo "edges"
out=$(printf '' | python3 -I "$F"); [ -z "$out" ] && ok "nothing in, nothing out" || bad "nothing in, nothing out"
out=$(for i in $(seq 1 400); do echo "E: item number $i of a very long night"; done | python3 -I "$F")
[ "$(printf '%s' "$out" | wc -c)" -lt 4096 ] && ok "stays under ntfy's 4096 bytes" || bad "stays under ntfy's 4096 bytes"
has   "and says it was cut" "… (la suite dans le journal du job)"

echo; echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
