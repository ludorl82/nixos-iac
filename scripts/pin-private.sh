#!/usr/bin/env bash
# Keeps nixos-iac-private pinned to this repository.
#
# The fleet's configuration is public (this repository); the values that are
# not (private/) live in nixos-iac-private, a flake that takes this one as its
# `public` input and calls lib.mkFleet with them. comin follows the PRIVATE
# repository on every host, so a merge here deploys nothing until the private
# flake.lock names the new commit. This script writes that commit, and nothing
# else: one `pin:` commit per public commit it catches up to.
#
# Two branches, mirrored:
#
#   master   private master's lock follows public master. Forward only: a
#            public master that is not a descendant of the pinned commit is
#            refused (BROKEN), the same rule comin applies to a main branch.
#   canary   while public `canary` is strictly ahead of public master (the
#            weekly flake.lock bump, scripts/update-flake-lock.sh), private
#            `canary` is private master plus one commit pinning it, which is
#            the shape comin wants of a testing branch. Otherwise private
#            `canary` is reset to private master and the canaries switch back.
#
# Every host still stamps the PUBLIC revision (system.configurationRevision),
# so scripts/flake-canary.sh and the drift check keep comparing against this
# repository's branches, unchanged.
#
# The lock itself is written by nix, which the console does not have: on the
# bastion over ssh, with only flake.nix and flake.lock copied there.
#
# It also runs pin-file-private.sh, the same job for aws-iac-private and
# cloudflare-iac-private, and starts deploy-aws.sh when aws is not at the
# pinned commit: that host has no comin and builds nothing itself.
#
# Exit codes: 0 = in step (pinned, or nothing to do), 1 = broken.
set -euo pipefail

PUBLIC_REMOTE="${PIN_PUBLIC_REMOTE:-https://github.com/ludorl82/nixos-iac.git}"
PUBLIC_FLAKE="${PIN_PUBLIC_FLAKE:-github:ludorl82/nixos-iac}"
PRIVATE_REMOTE="${PIN_PRIVATE_REMOTE:-git@github.com:ludorl82/nixos-iac-private.git}"
WORK="${PIN_WORK:-$HOME/.iac-updates/nixos-iac-private}"     # dedicated clone
MIRROR="${PIN_MIRROR:-$HOME/.iac-updates/nixos-iac-public.git}"
NIX_HOST="${PIN_NIX_HOST:-worker2.tptpt.in}"
INPUT=public
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # before any cd

log() { echo "pin-private: $*"; }
broken() { echo "BROKEN: $*"; exit 1; }

# One at a time: the five-minute event and the daily job (which calls this
# script directly) share the clone below. A second run has nothing to add.
mkdir -p "$(dirname "$WORK")"
exec 8> "$WORK.lock"
flock -n 8 || { log "another run holds the clone; nothing to do"; exit 0; }

# The two OpenTofu repositories have the same split and a simpler pin (a file,
# no nix): done first and on its own, so that neither side holds the other up.
# Its verdict joins this script's at the end.
file_rc=0
"$(cd "$(dirname "$0")" && pwd)/pin-file-private.sh" || file_rc=1

# 288 runs a day through job-runner.sh, three small files each: keep a week.
find "${PIN_JOB_DIR:-$HOME/.local/state/jobs/pin-private}" -maxdepth 1 -type f -mtime +7 -delete 2>/dev/null || true

# lock_to <rev>: rewrite ./flake.lock so the public input is at <rev>.
lock_to() {
  if [ -n "${PIN_LOCK_CMD:-}" ]; then "$PIN_LOCK_CMD" "$1"; return; fi
  local tmp="/tmp/pin-private.$$"
  # ssh + cat, not scp: scp to the fleet has failed without a word before.
  ssh -4 "$NIX_HOST" "mkdir -p $tmp && cat > $tmp/flake.nix" < flake.nix
  ssh -4 "$NIX_HOST" "cat > $tmp/flake.lock" < flake.lock
  ssh -4 -n "$NIX_HOST" "cd $tmp && nix --extra-experimental-features 'nix-command flakes' \
    flake lock --override-input $INPUT $PUBLIC_FLAKE/$1" >&2
  ssh -4 -n "$NIX_HOST" "cat $tmp/flake.lock; rm -rf $tmp" > flake.lock.new
  [ -s flake.lock.new ] || { rm -f flake.lock.new; return 1; }
  mv flake.lock.new flake.lock
}

# pinned [<git rev>]: the public commit a flake.lock names (the worktree's, or
# the one of a commit).
pinned() {
  { if [ $# -eq 1 ]; then git show "$1:flake.lock"; else cat flake.lock; fi; } | python3 -c '
import json, sys
print(json.load(sys.stdin)["nodes"][sys.argv[1]]["locked"]["rev"])' "$INPUT"
}

commit_pin() { # commit_pin <branch word> <rev>
  git add flake.lock
  git commit -q -m "pin: nixos-iac $1 at ${2:0:8}" -m "Public-Pin: $2"
}

# --- what the public repository says -----------------------------------------
[ -d "$MIRROR" ] || git clone -q --bare "$PUBLIC_REMOTE" "$MIRROR" || broken "clone of the public repository"
git -C "$MIRROR" fetch -q --prune "$PUBLIC_REMOTE" '+refs/heads/*:refs/heads/*' || broken "fetch of the public repository"
pub_master=$(git -C "$MIRROR" rev-parse -q --verify refs/heads/master) || broken "public master not found"
pub_canary=$(git -C "$MIRROR" rev-parse -q --verify refs/heads/canary || true)

# --- private master ------------------------------------------------------------
[ -d "$WORK/.git" ] || git clone -q "$PRIVATE_REMOTE" "$WORK" || broken "clone of the private repository"
cd "$WORK"
git fetch -q origin --prune || broken "fetch of the private repository"
git checkout -q -B master origin/master
git reset -q --hard origin/master
git clean -qfd

cur=$(pinned) || broken "private flake.lock names no '$INPUT' input"
if [ "$cur" = "$pub_master" ]; then
  log "master already at ${cur:0:8}"
else
  git -C "$MIRROR" merge-base --is-ancestor "$cur" "$pub_master" 2>/dev/null \
    || broken "public master ${pub_master:0:8} does not descend from the pinned ${cur:0:8}; not pinning"
  lock_to "$pub_master" || broken "nix could not lock ${pub_master:0:8}"
  [ "$(pinned)" = "$pub_master" ] || broken "the lock nix wrote does not name ${pub_master:0:8}"
  commit_pin master "$pub_master"
  git push -q origin master || broken "push of private master"
  log "master pinned ${cur:0:8} -> ${pub_master:0:8}"
fi
priv_master=$(git rev-parse HEAD)

# --- private canary --------------------------------------------------------------
priv_canary=$(git rev-parse -q --verify origin/canary || true)
# none = no canary in flight (no branch, at master, or already merged into it);
# ahead = strictly ahead of master; diverged = master moved under it.
state=none
if [ -n "$pub_canary" ] && [ "$pub_canary" != "$pub_master" ] \
   && ! git -C "$MIRROR" merge-base --is-ancestor "$pub_canary" "$pub_master"; then
  if git -C "$MIRROR" merge-base --is-ancestor "$pub_master" "$pub_canary"; then state=ahead; else state=diverged; fi
fi
if [ "$state" = ahead ]; then
  if [ -n "$priv_canary" ] && [ "$(git rev-parse "$priv_canary^" 2>/dev/null)" = "$priv_master" ] \
     && [ "$(pinned "$priv_canary")" = "$pub_canary" ]; then
    log "canary already at ${pub_canary:0:8}"
  else
    git checkout -q -B canary master
    lock_to "$pub_canary" || broken "nix could not lock canary ${pub_canary:0:8}"
    [ "$(pinned)" = "$pub_canary" ] || broken "the lock nix wrote does not name canary ${pub_canary:0:8}"
    commit_pin canary "$pub_canary"
    git push -q -f origin canary || broken "push of private canary"
    git checkout -q master
    log "canary pinned at ${pub_canary:0:8}"
  fi
elif [ "$state" = diverged ]; then
  # Public master moved under the canary: flake-canary.sh rebases it at its
  # next run. Leave the private branch as it is until then.
  log "public canary ${pub_canary:0:8} is not on top of master; waiting for its rebase"
elif [ "$priv_canary" != "$priv_master" ]; then   # also when the branch is missing
  git push -q -f origin "master:canary" || broken "reset of private canary"
  log "no canary in flight; private canary reset to master"
else
  log "no canary in flight"
fi

# --- aws, which does not follow by itself ---------------------------------------
# deploy-aws.sh builds elsewhere and pushes. Detached, in its own job (own log,
# own lock): a long build must not hold back the next pin. Its verdict is read
# at the following runs; a commit that failed is tried again after an hour, and
# this job stays red meanwhile, because nothing else would say it.
DEPLOY="${PIN_DEPLOY_CMD-$HERE/job-runner.sh deploy-aws.sh}"
if [ -n "$DEPLOY" ]; then
  read -r d_state d_rev d_at < "${DEPLOY_AWS_STATE:-$HOME/.local/state/deploy-aws}/last" 2>/dev/null || true
  start=yes
  if [ "${d_rev:-}" = "$pub_master" ]; then
    if [ "$d_state" = ok ]; then
      start=no; log "aws at ${pub_master:0:8}"
    else
      echo "BROKEN: aws was not deployed at ${pub_master:0:8} (log: ~/.local/state/jobs/deploy-aws)"; file_rc=1
      [ $(($(date +%s) - ${d_at:-0})) -ge 3600 ] || start=no
    fi
  fi
  if [ $start = yes ]; then
    log "starting the aws deploy at ${pub_master:0:8}"
    # 8 and 9 are the locks of this script and of its runner: not to be inherited.
    # shellcheck disable=SC2086
    setsid $DEPLOY < /dev/null > /dev/null 2>&1 8>&- 9>&- &
  fi
fi
exit $file_rc
