#!/usr/bin/env bash
# Tests for decision-jour.py — the forced command behind the bench's key on
# the console: the night's verdicts turned into the bench's set of the day.
# A fake state folder, no model, nothing leaves the machine.
#
# Proven: the newest FINISHED run A is the one read (a run without
# judged.json, another letter's run are not); a « confirmed » is a true case
# and a « contradicted » a false one, with the claim and every proof excerpt;
# « unverifiable », a mechanical renewal, a verdict without a proof or a claim,
# and a case too long are left out; the set is capped with the false cases
# kept first; no run is an empty set and exit 0; a broken run is exit 1 and no
# line; what the client asked is ignored.
set -uo pipefail
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
D="$SCRIPTS/decision-jour.py"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/decision-jour-test.XXXXXX"); trap 'rm -rf "$ROOT"' EXIT
export DECISION_JOUR_STATE="$ROOT/night"
pass=0; failed=0
ok()  { printf '  \033[32mok\033[0m   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failed=$((failed+1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || { bad "$1"; printf '       wanted [%s] got [%s]\n' "$3" "$2"; }; }
J()   { python3 -c "import json,sys; d=json.loads(sys.stdin.read().split(' ',1)[1]); print($1)"; }

printf '\n\033[1m== no run at all\033[0m\n'
out=$("$D"); rc=$?
is "exit 0" "$rc" 0
is "an empty set, on one marked line" "$out" 'DECISION-JOUR {"date": null, "source": "verdicts de la nuit (session A)", "cas": []}'

printf '\n\033[1m== the newest finished run A\033[0m\n'
run() { mkdir -p "$ROOT/night/$1"; printf '%s' "$2" > "$ROOT/night/$1/verdicts.json"; [ -n "${3:-}" ] && printf '%s' "$3" > "$ROOT/night/$1/judged.json"; }
JUDGED='[{"num":1,"text":"llama-server écoute sur `11434`"},{"num":2,"text":"la console expose `2223`"},{"num":3,"text":"bob est le maître NUT"},{"num":4,"text":"renouvelée"},{"num":5,"text":"sans preuve"},{"num":7,"text":"deux preuves"},{"num":8,"text":"trop longue"}]'
LONG=$(python3 -c "print('x'*1500)")
VERDICTS='{"1":{"status":"confirmed","excerpt":"services.llama.port = 11434;","proofs":[{"repo":"nixos-iac","path":"a","excerpt":"services.llama.port = 11434;"}]},
"2":{"status":"contradicted","repo":"nixos-iac","path":"b","excerpt":"ports = [ \"2222:22\" ];"},
"3":{"status":"unverifiable","excerpt":""},
"4":{"status":"confirmed","note":"renewed","mechanical":true,"excerpt":"x = 1"},
"5":{"status":"confirmed","excerpt":""},
"6":{"status":"confirmed","excerpt":"no claim of that number"},
"7":{"status":"confirmed","excerpt":"a = 1","proofs":[{"excerpt":"a = 1"},{"excerpt":"b = 2"},{"excerpt":"a = 1"}]},
"8":{"status":"confirmed","excerpt":"'"$LONG"'"}}'
run run-A-20261225T075000Z '{"1":{"status":"confirmed","excerpt":"old night"}}' '[{"num":1,"text":"old"}]'
run run-A-20261226T075000Z "$VERDICTS" "$JUDGED"
run run-A-20261227T075000Z "$VERDICTS"                       # still running: no judged.json yet
run run-C-20261228T075000Z "$VERDICTS" "$JUDGED"             # another letter
out=$(SSH_ORIGINAL_COMMAND='cat /etc/passwd' "$D" ignored); rc=$?
is "exit 0" "$rc" 0
is "one line" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 1
is "the run's date" "$(J 'd["date"]' <<<"$out")" 2026-12-26
is "three cases: yes, no, and the one with two proofs" "$(J 'len(d["cas"])' <<<"$out")" 3
is "every case is of the use « verdict »" "$(J 'sorted({c["usage"] for c in d["cas"]})' <<<"$out")" "['verdict']"
is "the contradicted one comes first, and is false" "$(J '(d["cas"][0]["attendu"], d["cas"][0]["etat"])' <<<"$out")" \
   "(False, 'Phrase : la console expose \`2223\`\\nCode :\\nports = [ \"2222:22\" ];')"
is "a confirmed one is true, with claim and proof" "$(J '[c["attendu"] for c in d["cas"] if "11434;" in c["etat"] and "écoute sur" in c["etat"]]' <<<"$out")" "[True]"
is "every proof once" "$(J '[c["etat"] for c in d["cas"] if "deux preuves" in c["etat"]]' <<<"$out")" "['Phrase : deux preuves\\nCode :\\na = 1\\nb = 2']"

printf '\n\033[1m== the cap keeps the false cases\033[0m\n'
python3 - "$ROOT/night/run-A-20261229T075000Z" <<'PY'
import json, os, sys
d = sys.argv[1]; os.makedirs(d)
json.dump([{"num": i, "text": f"claim {i}"} for i in range(200)], open(f"{d}/judged.json", "w"))
json.dump({str(i): {"status": "contradicted" if i % 4 == 0 else "confirmed", "excerpt": f"v = {i}"} for i in range(200)},
          open(f"{d}/verdicts.json", "w"))
PY
out=$("$D")
is "sixty cases, half of them false" "$(J '(len(d["cas"]), sum(not c["attendu"] for c in d["cas"]))' <<<"$out")" "(60, 30)"
is "the same run gives the same set" "$("$D")" "$out"

printf '\n\033[1m== a broken run says so\033[0m\n'
run run-A-20261230T075000Z '{not json' '[]'
out=$("$D" 2>/dev/null); rc=$?
is "exit 1" "$rc" 1
is "and no line" "$out" ""

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
