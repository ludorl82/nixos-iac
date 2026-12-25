#!/usr/bin/env bash
# Tests for bob-essai.sh: the PR an earlier run left open is taken up again.
#
# The whole script runs, against a throwaway bare repo. `gh`, `npm` and `curl`
# are stubs in $HOME/.local/bin, which the script puts first in its PATH; the
# stubbed `gh pr list` applies the script's own --jq filter to a fixture, so
# the choice of PRs is what is tested, not a copy of it.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/bob-essai-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()  { printf '  \033[32mok\033[0m   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failed=$((failed+1)); sed 's/^/       /' "$W/out" "$W/gh.log"; }
has()  { if grep -qF -- "$2" "$W/$1" 2>/dev/null; then ok "$3"; else bad "$3"; fi; }
hasnt() { if grep -qF -- "$2" "$W/$1" 2>/dev/null; then bad "$3"; else ok "$3"; fi; }

FAILED='> **Site guards failed**: x

A test built from the bench, untouched: `scripts/essai-from-banc.py old`.'

# world <name>: a site whose dev offers the model « new » and whose branch
# essai/old holds an earlier test, plus the stubs.
world() {
  W="$ROOT/$1"; export W
  mkdir -p "$W/home/.local/bin" "$W/seed/scripts"
  : > "$W/gh.log"; : > "$W/kuma.log"; echo '[]' > "$W/prs.json"
  git init -q --bare "$W/labodeludo.dev.git"
  git init -q -b dev "$W/seed"
  cat > "$W/seed/scripts/essai-from-banc.py" <<'PY'
import os, sys
if "--list" in sys.argv:
    print("new"); sys.exit()
os.makedirs("scripts/essais", exist_ok=True)
open("scripts/essais/new.json", "w").write("{}")
open("src/data/banc-modeles.json", "w").write('{"new": {"nom": "New"}}')
print("scripts/essais/new.json: ok")
PY
  mkdir -p "$W/seed/src/data"; echo '{}' > "$W/seed/src/data/banc-modeles.json"
  gitq add . && gitq commit -qm dev && gitq push -q "$W/labodeludo.dev.git" dev
  gitq checkout -q -b essai/old
  mkdir -p "$W/seed/scripts/essais"; echo '{}' > "$W/seed/scripts/essais/old.json"
  [ -z "${EXTRA:-}" ] || echo x > "$W/seed/$EXTRA"
  gitq add . && gitq commit -qm old && gitq push -q "$W/labodeludo.dev.git" essai/old
  OLD=$(gitq rev-parse HEAD)
  gitq diff --name-only dev essai/old > "$W/files"

  cat > "$W/home/.local/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$W/gh.log"
case "$1 $2" in
  "pr list") while [ $# -gt 0 ]; do [ "$1" = --jq ] && f=$2; shift; done; jq -r "$f" "$W/prs.json" ;;
  "pr view") cat "$W/files" ;;
  "pr create") echo "https://x/pull/9" ;;
  "pr merge") [ ! -e "$W/no-merge" ] ;;
esac
STUB
  # The build fails when the test named in $W/bad is in the tree, or always
  # with « all », and prints a route whose name contains « refuse ».
  cat > "$W/home/.local/bin/npm" <<'STUB'
#!/usr/bin/env bash
[ "$1" = run ] || exit 0
ls scripts/essais >> "$W/built.log"
b=$(cat "$W/bad" 2>/dev/null) || exit 0
[ "$b" = all ] || [ -e "scripts/essais/$b.json" ] || exit 0
echo "  ├─ /casts/la-verification-refuse-pour-vrai/index.html"
echo "check-diagram: a claim is not in the topology"
exit 1
STUB
  printf '#!/usr/bin/env bash\necho "$*" >> "$W/kuma.log"\n' > "$W/home/.local/bin/curl"
  chmod +x "$W/home/.local/bin/"*
}
gitq() { git -C "$W/seed" -c user.email=t@t -c user.name=t "$@"; }
pr() { # <branch> <draft> <fork> <body>
  jq -n --arg b "$1" --arg s "$OLD" --argjson d "$2" --argjson f "$3" --arg t "$4" \
    '[{number:5,url:"https://x/pull/5",headRefName:$b,headRefOid:$s,isDraft:$d,isCrossRepository:$f,body:$t}]' > "$W/prs.json"
}
state() { mkdir -p "$W/home/.local/state/bob-essai"; echo "$(date -d '12 hours ago' +%F) $1" > "$W/home/.local/state/bob-essai/last-night"; }
run() { HOME="$W/home" GH_BASE="$W" BANC_DIR="$W" KUMA_PUSH_URL=http://kuma bash "$SCRIPTS/bob-essai.sh" > "$W/out" 2>&1; rc=$?; }

say "a draft whose build passes now is merged, and is the night's test"
world resumed; pr essai/old true false "$FAILED"; run
has gh.log "pr ready https://x/pull/5" "leaves draft"
has gh.log "pr merge https://x/pull/5 --merge --delete-branch=false --match-head-commit $OLD" "merged at the head that was built"
has built.log "old.json" "its own files were in the build"
hasnt gh.log "pr create" "no second test the same night"
has kuma.log "status=up" "Kuma up"
has home/.local/state/bob-essai/last-night " ok" "the night is recorded"

say "a draft that still fails stays open; the next model gets its turn"
world failing; pr essai/old true false "$FAILED"; echo old > "$W/bad"; run
hasnt gh.log "pr ready" "stays a draft"
has gh.log "--head essai/new" "the new test is built"
has gh.log "pr merge https://x/pull/9" "and merged"
has out "a claim is not in the topology" "the log gives the real reason"
hasnt out "refuse-pour-vrai" "and not a page name"
has kuma.log "status=down" "Kuma says a PR is stuck"
hasnt kuma.log "status=up" "and is not turned green"

say "a second pass the same night tries the draft, and builds nothing new"
world second; pr essai/old true false "$FAILED"; state open; run
has gh.log "pr merge https://x/pull/5" "merged"
world second-fails; pr essai/old true false "$FAILED"; state open; echo all > "$W/bad"; run
hasnt gh.log "pr create" "still failing: no other test"
has kuma.log "status=down" "Kuma stays down"
world second-ok; pr essai/old true false "$FAILED"; state ok; run
hasnt gh.log "pr " "a night already done: nothing is touched"

say "PRs that are not this chain's to merge"
world person; pr essai/old true false "${FAILED#*x}"; run
hasnt gh.log "pull/5" "a draft set aside by a person"
world fork; pr essai/old true true "$FAILED"; run
hasnt gh.log "pull/5" "a fork's"
world other; pr feature/old true false "$FAILED"; run
hasnt gh.log "pull/5" "another branch"
EXTRA=package.json world extra; pr essai/old true false "$FAILED"; run
hasnt gh.log "pr merge https://x/pull/5" "one that touches another file"
has out "file not allowed: package.json" "and the log says which"
world moved; pr essai/old true false "$FAILED"; sed -i "s/$OLD/${OLD//[0-9]/a}/" "$W/prs.json"; run
hasnt gh.log "pr merge https://x/pull/5" "one whose branch moved since the list"

say "a ready PR whose merge had failed is tried again"
world ready; pr essai/old false false "${FAILED#*x}"; run
has gh.log "pr merge https://x/pull/5" "merged"
world nomerge; pr essai/old true false "$FAILED"; state open; touch "$W/no-merge"; run
has kuma.log "status=down" "a merge that fails again: Kuma down"
if [ "$rc" -ne 0 ]; then ok "and a non-zero exit"; else bad "and a non-zero exit"; fi

say "no PR left open: the usual night"
world usual; run
has gh.log "pr merge https://x/pull/9" "the new test is merged"
has kuma.log "status=up" "Kuma up"
# The build rewinds what it rewrote itself; the registry is part of the test.
git -C "$W/labodeludo.dev.git" show essai/new:src/data/banc-modeles.json > "$W/registry"
has registry '"nom": "New"' "the refreshed name registry is in the pushed branch"
world newfails; echo new > "$W/bad"; run
has gh.log "--draft" "a new test that fails is a draft"
has home/.local/state/bob-essai/last-night " open" "recorded as open"

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
