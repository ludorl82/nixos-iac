#!/usr/bin/env bash
# Tests for night-queue.sh: the queue is settled in batches, each pushed on its own.
#
# WHY. On 2026-12-25 one session for 24 entries filled its context and ended with
# rc=0, no report and nothing changed; the job said « no change » and was green.
# Proven here: every entry gets its turn, a batch without a report or without
# progress is dropped and retried smaller, repeated failure is red and keeps the
# batches already pushed, and a file outside the allowed ones is never pushed.
#
# OpenCode, ssh, curl and the lease are fakes; git runs against local remotes.
set -uo pipefail
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/night-queue-test.XXXXXX"); trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
chk() { if eval "$2"; then echo "  ok    $1"; pass=$((pass+1)); else echo "  FAIL  $1"; sed 's/^/        /' "$W/log"; failed=$((failed+1)); fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

setup() { # setup <case> <entries>
  W="$ROOT/$1"; mkdir -p "$W/home/.local/bin" "$W/gh" "$W/seed/nuit"
  for d in nixos-iac k3s-iac aws-iac cloudflare-iac pfsense-iac ha-iac labodeludo.dev mcp-servers; do
    git init -q -b master "$W/r"; git -C "$W/r" commit -q --allow-empty -m x
    git clone -q --bare "$W/r" "$W/gh/$d.git"; rm -rf "$W/r"
  done
  { echo "# Queue"; for i in $(seq 1 "$2"); do printf '\n## 2026-12-25 · entry %s\n- Affirmation : x\n' "$i"; done; } > "$W/seed/nuit/incertitudes.md"
  { echo doc; seq -s ' ' 1 3000; echo; echo end; } > "$W/seed/current-state.md"; echo traps > "$W/seed/nuit/pieges.md"
  git init -q -b master "$W/seed"; git -C "$W/seed" add .; git -C "$W/seed" commit -q -m seed
  git clone -q --bare "$W/seed" "$W/gh/labo.git"
  printf '#!/bin/sh\nexit 0\n' > "$W/home/.local/bin/ssh"
  printf '#!/bin/sh\necho "$*" >> "%s/curl"\n' "$W" > "$W/home/.local/bin/curl"
  printf '#!/bin/sh\nexit 0\n' > "$W/lease"
  # The fake session n does line n of $W/plan: ok | leave | silent | noprogress | stray
  cat > "$W/home/.local/bin/opencode" <<F
#!/usr/bin/env python3
import json, os, re, sys, datetime
if "--version" in sys.argv: print("test"); sys.exit()
W = "$W"
n = int(open(W+"/n").read()) if os.path.exists(W+"/n") else 0
open(W+"/n", "w").write(str(n+1))
plan = open(W+"/plan").read().split(); what = plan[min(n, len(plan)-1)]
prompt = json.load(open(os.environ["OPENCODE_CONFIG"]))["agent"]["queue"]["prompt"]
mx = int(re.search(r"at most (\d+) entries", prompt).group(1))
r = open("readable/current-state.md").read().splitlines()
doc = open("labo/current-state.md").read().split("\\n")
back = "".join(l.split(": ", 1)[1] for l in r if re.match(r"L2\\.\\d+: ", l))
open(W+"/readable", "w").write("yes" if max(map(len, r)) < 1000 and back == doc[1] and "L4: end" in r else "no")
open(W+"/sizes", "a").write(f"{mx} ")
today = datetime.date.today().isoformat()
f = "labo/nuit/incertitudes.md"
head, *es = re.split(r"(?m)^(?=## )", open(f).read())
out, done = [], 0
for e in es:
    if done < mx and f"- file ({today})" not in e and what != "noprogress":
        done += 1
        if what == "leave": out.append(e.rstrip()+f"\n- file ({today}) : manque\n\n")
        continue
    out.append(e)
open(f, "w").write(head+"".join(out))
if what == "stray": open("labo/other.md", "w").write("x")
print(json.dumps({"type": "step_start"}))
text = "Continue if you have next steps" if what == "silent" else f"- report\nsummary: {done} handled"
print(json.dumps({"part": {"type": "text", "text": text}}))
F
  chmod +x "$W"/home/.local/bin/* "$W/lease"
}
run() { # run <plan> [VAR=value…]
  echo "$1" > "$W/plan"; shift
  env HOME="$W/home" GH_BASE="$W/gh" LEASE_BOB_CMD="$W/lease" KUMA_PUSH_URL=http://kuma.invalid GUARD_STEP=0.1 NIGHT_QUEUE_BATCH=6 "$@" \
    bash "$SCRIPTS/night-queue.sh" > "$W/log" 2>&1; rc=$?
  sizes=$(cat "$W/sizes" 2>/dev/null); commits=$(( $(git -C "$W/gh/labo.git" rev-list --count master) - 1 ))
  left=$(git -C "$W/gh/labo.git" show master:nuit/incertitudes.md | grep -c '^## ')
}
echo "night-queue.sh"
setup all 14; run ok
chk "14 entries: batches of 6, 6, 2, each pushed, green" '[ $rc = 0 ] && [ "$sizes" = "6 6 2 " ] && [ $commits = 3 ] && [ $left = 0 ] && grep -q status=up "$W/curl"'
chk "the model gets every long line whole, folded and numbered" '[ "$(cat "$W/readable")" = yes ]'
setup leave 8; run leave
chk "entries left with today's note are not handled twice" '[ $rc = 0 ] && [ "$sizes" = "6 2 " ] && [ $left = 8 ]'
setup silent 6; run "silent ok"
chk "a session without a report is dropped, then retried smaller" '[ $rc = 0 ] && [ "$sizes" = "6 3 3 " ] && [ $commits = 2 ] && [ $left = 0 ]'
setup stuck 9; run "ok noprogress"
chk "no progress three times: red, the pushed batch stays" '[ $rc = 1 ] && [ $commits = 1 ] && [ $left = 3 ] && grep -q status=down "$W/curl"'
setup row 12; run "silent ok silent ok silent ok silent ok"
chk "failures that are not in a row do not stop the run" '[ $rc = 0 ] && [ $left = 0 ] && [ "$(grep -c "batch dropped" "$W/log")" -ge 3 ]'
setup default 4; run ok NIGHT_QUEUE_BATCH=
chk "three entries per session by default" '[ $rc = 0 ] && [ "$sizes" = "3 1 " ]'
setup stray 3; run stray
chk "a file outside the allowed ones: red, nothing pushed" '[ $rc = 1 ] && [ $commits = 0 ]'
setup cap 9; run ok NIGHT_QUEUE_MAX=4
chk "the cap leaves the rest for tomorrow, green" '[ $rc = 0 ] && [ "$sizes" = "4 " ] && [ $left = 5 ]'
setup late 3; run ok NIGHT_QUEUE_MINUTES=3
chk "no time left with entries to do: red" '[ $rc = 1 ] && [ $commits = 0 ] && grep -q "plus de temps" "$W/log"'
setup empty 0; run ok
chk "an empty queue is green, without a session" '[ $rc = 0 ] && [ ! -e "$W/n" ]'
printf '\n%d passed, %d failed\n' "$pass" "$failed"; [ "$failed" = 0 ]
