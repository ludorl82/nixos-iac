#!/usr/bin/env bash
# Deploys `aws` from another machine: built on vega, copied over, activated.
#
# WHY (2026-12-27). aws is the sole k3s control plane, on 4 GB. It ran comin
# like every other host, so each merge made it evaluate the whole flake next to
# k3s, etcd and Kuma: twice in three days it ran out of memory seconds into an
# evaluation and froze for some 40 minutes. It no longer evaluates or builds
# anything (comin off, max-jobs 0 in hosts/aws). This does the work instead:
#
#   1. on a builder (vega, else stella): evaluate and build the PRIVATE flake at
#      the commit pin-private.sh last pinned, the one comin follows elsewhere;
#   2. on aws: fetch from the public cache what it can, then receive the rest
#      as a stream through this console (no key from the builder to aws);
#   3. on aws: activate, in a unit of its own, so that a cut connection or a
#      restarting sshd does not stop it halfway.
#
# Started by pin-private.sh when aws is not at the pinned commit. By hand:
#   ~/scripts/run-from-master.sh deploy-aws.sh            deploy
#   scripts/deploy-aws.sh --build-only [<private flake dir>]   build, no change
#
# Exit codes: 0 = aws runs the pinned commit (or, build only, it built), 1 = not.
set -euo pipefail

WORK="${PIN_WORK:-$HOME/.iac-updates/nixos-iac-private}"   # pin-private.sh's clone, read only
STATE="${DEPLOY_AWS_STATE:-$HOME/.local/state/deploy-aws}"
BUILDERS="${DEPLOY_AWS_BUILDERS:-vega.tptpt.in stella.tptpt.in}"
TARGET="${DEPLOY_AWS_TARGET:-aws}"
WAIT="${DEPLOY_AWS_WAIT:-600}"          # seconds an activation may take
SSH=${DEPLOY_AWS_SSH:-ssh -4 -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15}
NIX="nix --extra-experimental-features 'nix-command flakes'"
BDIR=.cache/deploy-aws                  # on the builder, under its home

mode=deploy; src=
if [ "${1:-}" = --build-only ]; then mode=build; src="${2:-}"; fi

log() { echo "deploy-aws: $*"; }
rev=
broken() {
  echo "BROKEN: $*"
  if [ "$mode" = deploy ] && [ -n "$rev" ]; then echo "failed $rev $(date +%s)" > "$STATE/last"; fi
  exit 1
}
on() { local h=$1; shift; $SSH "$h" "$@"; }

mkdir -p "$STATE"
if [ "$mode" = deploy ]; then
  rev=$(git -C "$WORK" show origin/master:flake.lock | python3 -c '
import json, sys
print(json.load(sys.stdin)["nodes"]["public"]["locked"]["rev"])') || broken "no pinned commit in $WORK"
  running=$(on -n "$TARGET" nixos-version --configuration-revision) || broken "$TARGET does not answer"
  if [ "$running" = "$rev" ]; then
    echo "ok $rev $(date +%s)" > "$STATE/last"
    log "$TARGET already at ${rev:0:8}"
    exit 0
  fi
  log "$TARGET is at ${running:0:8}, wanted ${rev:0:8}"
fi

# --- build, elsewhere --------------------------------------------------------
builder=
for h in $BUILDERS; do
  if on -n "$h" true 2>/dev/null; then builder=$h; break; fi
  log "$h does not answer"
done
[ -n "$builder" ] || broken "no builder answers ($BUILDERS)"

on -n "$builder" "umask 077; rm -rf $BDIR/src && mkdir -p $BDIR/src" || broken "$builder: no work directory"
if [ -n "$src" ]; then tar -C "$src" -cf - .; else git -C "$WORK" archive origin/master; fi \
  | on "$builder" "tar -xf - -C $BDIR/src" || broken "$builder: could not receive the flake"
log "building on $builder"
# The out-link keeps the closure from the builder's weekly GC: the next build
# starts from this one.
on -n "$builder" "cd $BDIR && $NIX build --out-link result \"path:\$PWD/src#nixosConfigurations.aws.config.system.build.toplevel\"; rc=\$?; rm -rf src; exit \$rc" \
  || broken "the build failed on $builder"
out=$(on -n "$builder" "readlink -f $BDIR/result") || broken "$builder: no result"
case "$out" in /nix/store/*-nixos-system-aws-*) ;; *) broken "unexpected result '$out'" ;; esac
log "built $out"
[ "$mode" = deploy ] || exit 0

# --- copy ----------------------------------------------------------------------
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
on -n "$builder" "nix-store -qR $out" > "$tmp/closure" || broken "$builder: closure"
missing() { on "$TARGET" "xargs -r nix-store --check-validity --print-invalid" < "$tmp/closure" > "$tmp/missing"; }
missing || broken "$TARGET: could not list what it lacks"
log "$(wc -l < "$tmp/missing") of $(wc -l < "$tmp/closure") paths to bring"
if [ -s "$tmp/missing" ]; then
  # From the cache first: aws has the better link. Paths the cache lacks fail
  # here, which is expected; the stream below brings them.
  on "$TARGET" "xargs -r nix-store --realise --keep-going --option max-jobs 0 >/dev/null 2>&1" < "$tmp/missing" || true
  missing || broken "$TARGET: could not list what it lacks"
  log "$(wc -l < "$tmp/missing") paths from $builder"
fi
if [ -s "$tmp/missing" ]; then
  on "$builder" "xargs -r nix-store --export | gzip -1" < "$tmp/missing" \
    | on "$TARGET" "gunzip | nix-store --import >/dev/null" || broken "the copy to $TARGET failed"
fi
on -n "$TARGET" "nix-store --check-validity $out" || broken "$TARGET lacks the system after the copy"

# --- activate -------------------------------------------------------------------
rcfile=/run/deploy-aws.rc
on -n "$TARGET" "sudo rm -f $rcfile && sudo nix-env -p /nix/var/nix/profiles/system --set $out \
  && sudo systemd-run --quiet --collect --unit=deploy-aws-switch \
       --setenv=PATH=/run/wrappers/bin:/run/current-system/sw/bin --setenv=NIXOS_INSTALL_BOOTLOADER= \
       /bin/sh -c '$out/bin/switch-to-configuration switch; echo \$? > $rcfile'" \
  || broken "$TARGET: could not start the activation"
deadline=$((SECONDS + WAIT)); rc=
while [ -z "$rc" ] && [ $SECONDS -lt $deadline ]; do
  sleep "${DEPLOY_AWS_POLL:-5}"
  rc=$(on -n "$TARGET" "cat $rcfile 2>/dev/null" 2>/dev/null || true)
done
[ -n "$rc" ] || broken "no result from the activation after ${WAIT}s (journalctl -u deploy-aws-switch on $TARGET)"
now=$(on -n "$TARGET" "readlink /run/current-system") || broken "$TARGET does not answer after the activation"
[ "$now" = "$out" ] || broken "$TARGET runs $now, not $out (activation exit $rc)"
on -n "$TARGET" "systemctl is-active --quiet k3s && systemctl is-active --quiet wg-quick-wg0" \
  || broken "$TARGET is at ${rev:0:8} but k3s or WireGuard is down"
[ "$rc" = 0 ] || broken "$TARGET is at ${rev:0:8} but the activation exited $rc (journalctl -u deploy-aws-switch)"
echo "ok $rev $(date +%s)" > "$STATE/last"
log "$TARGET now at ${rev:0:8}"
