#!/usr/bin/env bash
# Keeps aws-iac-private and cloudflare-iac-private pinned to their public
# repositories.
#
# Same split as nixos-iac, simpler pin: the OpenTofu code is public
# (aws-iac, cloudflare-iac); the values, the private files and the plan,
# apply and drift workflows live in <name>-private, whose `public.pin` names
# the commit of the public repository they check out. A merge in the public
# repository changes nothing in the account until that file names the new
# commit. This script writes it, one `pin:` commit per catch-up, and the push
# to the private master is what starts `apply` there (fresh plan, destroy
# gate).
#
# Forward only: a public master that does not descend from the pinned commit
# is refused (BROKEN), and so is a pin file that is not a commit id.
#
# A repository that has not been split yet (no private clone here and none
# reachable, or no public.pin on its master) is skipped without a word of
# alarm: the script ships before the repositories move.
#
# Called by pin-private.sh, so by the five-minute Cronicle event and by the
# daily job. Exit codes: 0 = in step or nothing to do, 1 = broken.
set -uo pipefail

PUBLIC_BASE="${PIN_FILE_PUBLIC_BASE:-https://github.com/ludorl82}"
PRIVATE_BASE="${PIN_FILE_PRIVATE_BASE:-git@github.com:ludorl82}"
DIR="${PIN_FILE_DIR:-$HOME/.iac-updates}"
REPOS="${*:-${PIN_FILE_REPOS-aws-iac cloudflare-iac}}"

rc=0
log() { echo "pin-file-private: $*"; }
broken() { echo "BROKEN: $*"; rc=1; }

pin_one() {
  local name=$1 work="$DIR/$1-private" mirror="$DIR/$1-public.git"
  local public="$PUBLIC_BASE/$name.git" private="$PRIVATE_BASE/$name-private.git"
  local pub cur

  if [ ! -d "$work/.git" ]; then
    git clone -q "$private" "$work" 2>/dev/null \
      || { log "$name: no private repository yet; skipped"; return 0; }
  fi
  git -C "$work" fetch -q origin --prune || { broken "$name: fetch of the private repository"; return 0; }
  git -C "$work" checkout -q -B master origin/master && git -C "$work" reset -q --hard origin/master \
    && git -C "$work" clean -qfd || { broken "$name: private checkout"; return 0; }
  [ -f "$work/public.pin" ] || { log "$name: no public.pin on the private master; not split yet, skipped"; return 0; }

  [ -d "$mirror" ] || git clone -q --bare "$public" "$mirror" || { broken "$name: clone of the public repository"; return 0; }
  git -C "$mirror" fetch -q --prune "$public" '+refs/heads/*:refs/heads/*' || { broken "$name: fetch of the public repository"; return 0; }
  pub=$(git -C "$mirror" rev-parse -q --verify refs/heads/master) || { broken "$name: public master not found"; return 0; }

  cur=$(tr -d '[:space:]' < "$work/public.pin")
  case "$cur" in
    *[!0-9a-f]*|"") broken "$name: public.pin is not a commit id"; return 0 ;;
  esac
  [ "${#cur}" -eq 40 ] || { broken "$name: public.pin is not a commit id"; return 0; }
  if [ "$cur" = "$pub" ]; then log "$name: already at ${cur:0:8}"; return 0; fi
  git -C "$mirror" merge-base --is-ancestor "$cur" "$pub" 2>/dev/null \
    || { broken "$name: public master ${pub:0:8} does not descend from the pinned ${cur:0:8}; not pinning"; return 0; }

  echo "$pub" > "$work/public.pin"
  git -C "$work" add public.pin \
    && git -C "$work" commit -q -m "pin: $name master at ${pub:0:8}" -m "Public-Pin: $pub" \
    && git -C "$work" push -q origin master \
    || { broken "$name: commit or push of the pin"; return 0; }
  log "$name: pinned ${cur:0:8} -> ${pub:0:8}"
}

mkdir -p "$DIR"
for r in $REPOS; do pin_one "$r"; done
exit $rc
