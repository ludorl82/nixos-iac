#!/usr/bin/env bash
# Tests for scripts/pin-file-private.sh against throwaway repositories: a
# "public" one whose master moves and a "private" one holding public.pin.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pinfile-test.XXXXXX")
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

mkdir "$ROOT/remotes"
g init -q --bare "$ROOT/remotes/one.git"; g init -q --bare "$ROOT/remotes/one-private.git"
g clone -q "$ROOT/remotes/one.git" "$ROOT/pub" 2>/dev/null
pubc() { ( cd "$ROOT/pub" && echo "$1" > "f-$1" && g add "f-$1" && g commit -qm "$1" && g rev-parse HEAD ); }
P1=$(pubc one); g -C "$ROOT/pub" push -q origin master
g clone -q "$ROOT/remotes/one-private.git" "$ROOT/priv" 2>/dev/null
privc() { ( cd "$ROOT/priv" && g pull -q origin master 2>/dev/null; printf '%s\n' "$1" > public.pin && g add -A && g commit -qm "$2" && g push -q origin master ); }
privc "$P1" split
pin()  { g -C "$ROOT/remotes/one-private.git" show master:public.pin; }
subj() { g -C "$ROOT/remotes/one-private.git" log -1 --format=%s master; }
count() { g -C "$ROOT/remotes/one-private.git" rev-list --count master; }

run() {
  OUT=$(PIN_FILE_PUBLIC_BASE="$ROOT/remotes" PIN_FILE_PRIVATE_BASE="$ROOT/remotes" PIN_FILE_DIR="$ROOT/work" \
        bash "$SCRIPTS/pin-file-private.sh" "$@" 2>&1); RC=$?
}

say "in step: nothing to do"
run one
is "exit code" "$RC" 0
has "says so" "one: already at ${P1:0:8}"
is "no commit added" "$(count)" 1

say "public master moves: one pin commit"
P2=$(pubc two); g -C "$ROOT/pub" push -q origin master
run one
is "exit code" "$RC" 0
is "the pin names the new commit" "$(pin)" "$P2"
is "commit subject" "$(subj)" "pin: one master at ${P2:0:8}"
is "trailer" "$(g -C "$ROOT/remotes/one-private.git" log -1 --format=%b master | tr -d '\n')" "Public-Pin: $P2"
is "exactly one commit" "$(count)" 2
run one
is "second run adds nothing" "$(count)" 2

say "two public commits at once: still one pin commit, at the tip"
pubc three >/dev/null; P4=$(pubc four); g -C "$ROOT/pub" push -q origin master
run one
is "the pin is the tip" "$(pin)" "$P4"
is "one more commit" "$(count)" 3

say "a private change between two pins is kept"
( cd "$ROOT/priv" && g pull -q origin master && echo v > values && g add values && g commit -qm values && g push -q origin master )
P5=$(pubc five); g -C "$ROOT/pub" push -q origin master
run one
is "pinned on top of it" "$(pin)" "$P5"
is "the values file is still there" "$(g -C "$ROOT/remotes/one-private.git" show master:values)" v

say "public master rewritten: refused"
( cd "$ROOT/pub" && g reset -q --hard "$P2" && echo other > g && g add g && g commit -qm other && g push -q -f origin master )
before=$(count)
run one
is "exit code" "$RC" 1
has "BROKEN" "does not descend from the pinned ${P5:0:8}"
is "nothing pushed" "$(count)" "$before"
is "the pin is unchanged" "$(pin)" "$P5"

say "a pin file that is not a commit id: refused"
privc "master" "bad pin"
before=$(count)
run one
is "exit code" "$RC" 1
has "BROKEN" "public.pin is not a commit id"
is "nothing pushed" "$(count)" "$before"

say "a repository that is not split yet is skipped, and does not stop the next"
g init -q --bare "$ROOT/remotes/two.git"; g init -q --bare "$ROOT/remotes/two-private.git"
g clone -q "$ROOT/remotes/two.git" "$ROOT/pub2" 2>/dev/null
( cd "$ROOT/pub2" && echo a > a && g add a && g commit -qm a && g push -q origin master )
g clone -q "$ROOT/remotes/two-private.git" "$ROOT/priv2" 2>/dev/null
( cd "$ROOT/priv2" && echo code > main.tf && g add -A && g commit -qm "still the whole repository" && g push -q origin master )
run absent two
is "exit code" "$RC" 0
has "no private repository" "absent: no private repository yet; skipped"
has "no pin file" "two: no public.pin on the private master; not split yet, skipped"
is "nothing pushed to it" "$(g -C "$ROOT/remotes/two-private.git" rev-list --count master)" 1

say "one broken, one fine: the fine one is still pinned, and the run is red"
( cd "$ROOT/priv2" && printf '%s\n' "$(g -C "$ROOT/pub2" rev-parse HEAD)" > public.pin && rm main.tf && g add -A && g commit -qm split && g push -q origin master )
T2=$( cd "$ROOT/pub2" && echo b > b && g add b && g commit -qm b && g push -q origin master && g rev-parse HEAD )
run one two
is "exit code" "$RC" 1
is "two is pinned" "$(g -C "$ROOT/remotes/two-private.git" show master:public.pin)" "$T2"

say "the split commit carries a placeholder: refused until it names a commit"
( cd "$ROOT/priv2" && g pull -q origin master && echo 0000000000000000000000000000000000000000 > public.pin && g add -A && g commit -qm zero && g push -q origin master )
run two
is "exit code" "$RC" 1
has "BROKEN" "does not descend from the pinned 00000000"

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
