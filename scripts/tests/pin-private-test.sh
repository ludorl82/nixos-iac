#!/usr/bin/env bash
# Tests for scripts/pin-private.sh against two throwaway repositories: a
# "public" one whose master and canary move, and a "private" one holding a
# flake.lock. nix is replaced by a stub that rewrites the pinned revision.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pinpriv-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
say() { printf '\n== %s\n' "$*"; }
ok()  { printf '  ok   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n' "$*"; failed=$((failed+1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 — wanted '$3', got '$2'"; }
has() { case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1 — output lacks '$2': $OUT" ;; esac; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
g() { git -c init.defaultBranch=master "$@"; }

cat > "$ROOT/lock.sh" <<'STUB'
#!/usr/bin/env bash
# stands in for `nix flake lock --override-input public …/<rev>`
[ -e "$PIN_TEST_FAIL" ] && exit 1
python3 - "$1" <<'PY'
import json, sys
d = json.load(open("flake.lock"))
d["nodes"]["public"]["locked"]["rev"] = sys.argv[1]
json.dump(d, open("flake.lock", "w"), indent=2)
PY
STUB
chmod +x "$ROOT/lock.sh"

g init -q --bare "$ROOT/public.git"; g init -q --bare "$ROOT/private.git"
g clone -q "$ROOT/public.git" "$ROOT/pub" 2>/dev/null
pubc() { ( cd "$ROOT/pub" && echo "$1" > "f-$1" && g add "f-$1" && g commit -qm "$1" && g rev-parse HEAD ); }
P1=$(pubc one); g -C "$ROOT/pub" push -q origin master
g clone -q "$ROOT/private.git" "$ROOT/priv" 2>/dev/null
( cd "$ROOT/priv" && printf '{"nodes":{"public":{"locked":{"rev":"%s"}}}}' "$P1" > flake.lock \
  && echo x > flake.nix && g add -A && g commit -qm split && g push -q origin master )

run() {
  OUT=$(PIN_PUBLIC_REMOTE="$ROOT/public.git" PIN_PRIVATE_REMOTE="$ROOT/private.git" \
        PIN_WORK="$ROOT/work" PIN_MIRROR="$ROOT/mirror.git" PIN_LOCK_CMD="$ROOT/lock.sh" \
        PIN_JOB_DIR="$ROOT/jobs" PIN_TEST_FAIL="$ROOT/fail" PIN_FILE_REPOS="" DEPLOY_AWS_STATE="$ROOT/deploy" \
        PIN_DEPLOY_CMD="${DEPLOY_CMD:-}" bash "$SCRIPTS/pin-private.sh" 2>&1); RC=$?
}
priv() { g -C "$ROOT/private.git" rev-parse -q --verify "$1" 2>/dev/null; }
pin_of() { g -C "$ROOT/private.git" show "$1:flake.lock" | python3 -c 'import json,sys; print(json.load(sys.stdin)["nodes"]["public"]["locked"]["rev"])'; }
count() { g -C "$ROOT/private.git" rev-list --count "$1"; }

say "in step: nothing is written"
run; is "exit 0" "$RC" 0; has "says so" "master already at ${P1:0:8}"
is "no new commit" "$(count master)" 1
is "the canary branch is created at master" "$(priv canary)" "$(priv master)"

say "public master moves"
P2=$(pubc two); g -C "$ROOT/pub" push -q origin master
run; is "exit 0" "$RC" 0
is "private master names it" "$(pin_of master)" "$P2"
is "one commit for it" "$(count master)" 2
is "its trailer names the public commit" "$(g -C "$ROOT/private.git" log -1 --format=%b master | grep -c "^Public-Pin: $P2\$")" 1
run; is "a second run writes nothing" "$(count master)" 2

say "a canary in flight"
( cd "$ROOT/pub" && g checkout -q -b canary ); C1=$(pubc bump); g -C "$ROOT/pub" push -q origin canary
run; is "exit 0" "$RC" 0
is "private canary names the public canary" "$(pin_of canary)" "$C1"
is "one commit above private master" "$(g -C "$ROOT/private.git" rev-parse canary^)" "$(priv master)"
is "private master did not move" "$(pin_of master)" "$P2"
before=$(priv canary); run
is "a second run leaves the branch alone" "$(priv canary)" "$before"

say "public master moves under the canary"
( cd "$ROOT/pub" && g checkout -q master ); P3=$(pubc three); g -C "$ROOT/pub" push -q origin master
run; is "master follows" "$(pin_of master)" "$P3"
has "the canary waits for its rebase" "waiting for its rebase"
( cd "$ROOT/pub" && g checkout -q canary && g rebase -q master ); C2=$(g -C "$ROOT/pub" rev-parse HEAD)
g -C "$ROOT/pub" push -q -f origin canary
run; is "rebased canary is pinned" "$(pin_of canary)" "$C2"
is "again one commit above private master" "$(g -C "$ROOT/private.git" rev-parse canary^)" "$(priv master)"

say "promotion: public master takes the canary"
( cd "$ROOT/pub" && g checkout -q master && g merge -q --no-ff -m promote canary ); P4=$(g -C "$ROOT/pub" rev-parse HEAD)
g -C "$ROOT/pub" push -q origin master
run; is "master names the merge" "$(pin_of master)" "$P4"
has "the canary is an ancestor now: reset" "private canary reset to master"
is "private canary is private master" "$(priv canary)" "$(priv master)"

say "rollback: public canary reset to master"
( cd "$ROOT/pub" && g checkout -q -B canary master ); C3=$(pubc bump2); g -C "$ROOT/pub" push -q -f origin canary
run; is "pinned" "$(pin_of canary)" "$C3"
g -C "$ROOT/pub" push -q -f origin master:canary
run; is "private canary goes back to master" "$(priv canary)" "$(priv master)"

say "refusals"
n=$(count master)
( cd "$ROOT/pub" && g checkout -q master && g reset -q --hard HEAD~1 ); pubc rewritten >/dev/null
g -C "$ROOT/pub" push -q -f origin master
run; is "a rewritten public master is refused" "$RC" 1; has "and named" "does not descend"
is "nothing written" "$(count master)" "$n"
g -C "$ROOT/pub" push -q -f origin "$P4:master"; ( cd "$ROOT/pub" && g reset -q --hard "$P4" )
P6=$(pubc six); g -C "$ROOT/pub" push -q origin master
touch "$ROOT/fail"; run; is "nix failing is broken" "$RC" 1
is "and nothing is written" "$(count master)" "$n"
rm "$ROOT/fail"; run; is "it catches up at the next run" "$(pin_of master)" "$P6"

say "aws is deployed from here"
cat > "$ROOT/deploy.sh" <<'STUB'
#!/usr/bin/env bash
echo started >> "$ROOT_T/deploys"
STUB
chmod +x "$ROOT/deploy.sh"; export ROOT_T="$ROOT"; mkdir -p "$ROOT/deploy"; DEPLOY_CMD="$ROOT/deploy.sh"
deploys() { sleep 0.5; wc -l < "$ROOT/deploys" 2>/dev/null || echo 0; }
run; is "started when nothing is recorded" "$(deploys)" 1; is "and the pin is green" "$RC" 0
echo "ok $P6 $(date +%s)" > "$ROOT/deploy/last"
run; is "not started once aws is there" "$(deploys)" 1; has "says so" "aws at ${P6:0:8}"
echo "failed $P6 $(date +%s)" > "$ROOT/deploy/last"
run; is "a fresh failure is red" "$RC" 1; is "and not retried at once" "$(deploys)" 1
echo "failed $P6 $(($(date +%s) - 4000))" > "$ROOT/deploy/last"
run; is "an old failure is retried" "$(deploys)" 2; is "still red" "$RC" 1
P7=$(pubc seven); g -C "$ROOT/pub" push -q origin master
run; is "a new commit is started at once" "$(deploys)" 3; is "and green again" "$RC" 0

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" = 0 ]
