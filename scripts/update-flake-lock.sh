#!/usr/bin/env bash
# Weekly flake.lock bump → the `canary` branch. Runs in the console container
# on coquille (invoked by scripts/weekly-iac-updates.sh, the forced command of
# the Cronicle "Daily IaC updates" event, Sundays only).
#
# coquille has no nix (deliberately — /nix was reclaimed 2026-07-27), so the
# lock update itself runs on bob over SSH: copy flake.nix+flake.lock to a
# temp dir there, `nix flake update`, copy the lock back.
#
# Since 2026-09-16 nobody merges this. The bump is pushed to `canary`, which
# the canary hosts (labo.canary = true: worker3, worker4) follow as comin's
# testing branch and switch to within minutes. A PR canary → master is opened
# for the eval gate and the paper trail; scripts/flake-canary.sh promotes it
# (fast-forward master) after a day of healthy soak, or resets the branch on
# a red canary. This script never touches master directly.
#
# THE LLAMA.CPP PIN RIDES ALONG (2026-12-27, Ludo). bob's chat server runs a
# numbered llama.cpp release, pinned in pins.nix; scripts/llamacpp-pin.py moves
# that pin to the latest release once the model bench has measured qwen4 on it,
# and the change goes in the same canary commit. The canaries do not run the
# chat: the bench is its test, and bob takes the release at the promotion. A
# check that could not read its sources leaves the pin alone and ends this run
# non-zero, after the lock bump is pushed: a silent miss would last for weeks.
#
# One rolling branch: if a canary is still in flight (canary ahead of master)
# the bump is rebuilt on top of master and the branch force-pushed, so at
# most one canary is ever soaking and its clock restarts.
#
# Exit codes: 0 = ok (canary pushed, refreshed, or nothing to update),
# anything else = broken.
set -euo pipefail

WORK="$HOME/.iac-updates/nixos-iac"   # dedicated clone; never the interactive checkout
BRANCH="canary"
REMOTE_TMP="/tmp/flake-update.$$"

[ -d "$WORK/.git" ] || git clone -q git@github.com:ludorl82/nixos-iac.git "$WORK"
cd "$WORK"
git fetch -q origin --prune
git checkout -q master
git reset -q --hard origin/master

ssh bob.tptpt.in "mkdir -p $REMOTE_TMP"
trap 'ssh bob.tptpt.in "rm -rf $REMOTE_TMP" 2>/dev/null || true' EXIT
scp -q flake.nix flake.lock "bob.tptpt.in:$REMOTE_TMP/"
ssh bob.tptpt.in "cd $REMOTE_TMP && nix --extra-experimental-features 'nix-command flakes' flake update" >&2
scp -q "bob.tptpt.in:$REMOTE_TMP/flake.lock" flake.lock

llama_rc=0
llama=$(python3 scripts/llamacpp-pin.py pins.nix) || llama_rc=1
echo "$llama"

if git diff --quiet flake.lock pins.nix; then
  echo "flake.lock: no updates this week"
  exit $llama_rc
fi

summary=$(git diff flake.lock | grep -c '^+.*"lastModified"' || true)
pin=""
git diff --quiet pins.nix || pin="; ${llama#llama.cpp pin: }"
git checkout -q -B "$BRANCH"
git add flake.lock pins.nix
git commit -q -m "chore: weekly flake.lock update ($summary input(s) moved$pin)" \
  -m "Pushed to canary; worker3/worker4 switch to it now, master follows after a day of soak (scripts/flake-canary.sh)."
git push -q -f origin "$BRANCH"

if gh pr list -R ludorl82/nixos-iac --head "$BRANCH" --state open --json number --jq length | grep -q '^0$'; then
  gh pr create -R ludorl82/nixos-iac --head "$BRANCH" --base master \
    --title "chore: weekly flake.lock update (canary)" \
    --body "Automated weekly input bump (Cronicle → coquille → nix on bob), on the \`canary\` branch.

**Nobody merges this.** worker3 and worker4 follow \`canary\` as comin's testing branch and switch to it within minutes. \`scripts/flake-canary.sh\` (daily, 20:00) fast-forwards master to it once both canaries have run it for 24 h reachable, \`running\` and Ready in k3s, and the eval check here is green; if a canary is unhealthy or never deployed it, the branch is reset to master and this PR is closed with the reason. Every other host, aws included, deploys on promotion." >&2
  echo "flake.lock: canary pushed, PR opened ($summary input(s) moved)"
else
  echo "flake.lock: canary refreshed ($summary input(s) moved), soak clock restarts"
fi
exit $llama_rc
