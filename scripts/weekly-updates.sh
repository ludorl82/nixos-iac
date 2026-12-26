#!/usr/bin/env bash
# Weekly system updates — NixOS fleet + appliances.
#
# Rewritten 2026-07-26: the previous version ran `apt-get upgrade` on every
# host. The whole bare-metal fleet moved to NixOS on 2026-07-24/25, so that
# script could no longer do anything except fail. It also still targeted
# `master`, terminated 2026-07-23.
#
# Model (since 2026-08-02): coquille orchestrates, comin deploys. This script
# does NOT touch flake.lock and does NOT rebuild hosts — the 06:00 "Weekly
# IaC update PRs" job is the single flake.lock owner (bump built and
# eval-tested on bob, PR opened, merge is the deploy), and comin on every
# host (canary worker3, auto-deploy pipeline of 2026-07-30) builds and
# switches on its own. The rebuild loop that used to live here is gone: it
# double-built every host and stamped them revision "dirty" (rsync shipped
# no .git), breaking the nixos drift check. Convergence checking belongs to
# the daily drift check (Kuma 42).
#
# What remains here is what comin cannot do: the rolling kernel reboots
# (see below — comin detects `comin_need_to_reboot` but never acts on it),
# the bastion itself, the appliances (HA / QNAP / UniFi / Voice PE /
# pfSense), availability nags, the NFS probe, and the Kuma heartbeat.
#
# It used to push-deploy the docker host as well (the registry Pi: 2 GB, no
# comin, deployed via bob). That host was retired 2026-08-17 — the RETIRED
# block further down says why, and what it cost this script on the way out.
#
# DOES reboot hosts (since 2026-08-02, exercised live 2026-08-03): every one
# is a k3s node, so reboots go one at a time, least critical first, control
# plane last, each gated on Ready + no new unhealthy pods. --skip-reboots
# opts out. TWO hosts are deliberately not rebooted from that loop, because
# both would sever the run: worker2 (this script runs on it) and whichever
# node hosts the Cronicle pod (Cronicle's ssh session IS this run). Both are
# rebooted at the very end, deferred a minute, after the Kuma heartbeat.
#
# Usage:
#   weekly-updates.sh                     # full run
#   weekly-updates.sh --dry-run           # no changes anywhere
#   weekly-updates.sh --hosts bob,worker3 # subset (revision check only)
#   weekly-updates.sh --skip-reboots      # no kernel reboots this run
#   weekly-updates.sh --skip-appliances   # NixOS fleet only
#   weekly-updates.sh --no-gate           # skip health gating (emergencies)

set -uo pipefail

REPO="${REPO:-$HOME/nixos-iac}"
LOGDIR="$HOME/logs"
LOGFILE="$LOGDIR/weekly-updates.log"
NIX="/run/current-system/sw/bin/nix"
REMOTE_SRC="/tmp/nixos-iac-deploy"

# Least critical first; control plane last. Do not reorder casually.
# worker2 is deliberately ABSENT from the fleet list: this script RUNS on
# worker2 (the bastion since 2026-08-05) - rebooting it from the rolling
# loop would kill the run mid-flight and leave the node cordoned. It gets
# the same kernel check self-applied at the very end instead.
ALL_HOSTS=(luna worker1 worker3 worker4 stella vega bob aws)

# On-demand, non-k3s VMs handled OUTSIDE the k3s rolling loop below (they have
# no node to cordon or gate on Ready, so putting them in ALL_HOSTS would hang
# wait_node_ready and abort the run). arcade1/arcade2 are the gaming VMs on
# luna — usually OFF (they don't autostart), so they would only update when
# somebody sits down to play. The run wakes them, waits for comin, reboots
# and shuts them down again. See the dedicated block after the rolling loop.
ONDEMAND_VMS=(arcade1 arcade2)
ARCADE_HOST="${ARCADE_HOST:-luna}"
# Guests that could move but belong to one host: win11 on luna, which takes no
# movable VM (Ludo, 2026-12-26). Moved off, it could not come back.
PINNED_VMS=(win11)

NODE_READY_TIMEOUT="${NODE_READY_TIMEOUT:-300}"   # wait for a node to return Ready
PODS_SETTLE_TIMEOUT="${PODS_SETTLE_TIMEOUT:-300}" # wait for no NEW unhealthy pods

DRY_RUN=0
SKIP_REBOOTS=0
SKIP_APPLIANCES=0
NO_GATE=0
HOSTS=("${ALL_HOSTS[@]}")

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)            DRY_RUN=1 ;;
    --skip-reboots)       SKIP_REBOOTS=1 ;;
    --skip-appliances)    SKIP_APPLIANCES=1 ;;
    --no-gate)            NO_GATE=1 ;;
    --hosts)
      IFS=',' read -r -a REQ <<< "$2"; shift
      # Keep canonical order regardless of the order given on the CLI.
      HOSTS=()
      for c in "${ALL_HOSTS[@]}"; do
        for r in "${REQ[@]}"; do [ "$c" = "$r" ] && HOSTS+=("$c"); done
      done
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

mkdir -p "$LOGDIR"
NTFY_TOKEN=$(cat /run/agenix/ntfy-weekly-updates 2>/dev/null || true)   # ntfy user weekly-updates, write-only to alerts
ntfy_alert() {  # title, message, tags
  curl -s -m 10 -X POST https://ntfy.tptpt.net/alerts \
    -H "Authorization: Bearer $NTFY_TOKEN" -H "Title: $1" \
    -H "Priority: default" -H "Tags: $3" -d "$2" >/dev/null 2>&1
}
log() { echo "$*" | tee -a "$LOGFILE"; }

# ------------------------------------------------------------------- one run
# Single instance, enforced. Cronicle double-triggered this on 2026-08-03 and
# two full runs interleaved in the same log (the duplicate was killed by PID).
# Harmless-ish back then; not now that this script does rolling reboots — a
# concurrent pair could cordon and reboot two nodes at once, which is exactly
# what the one-at-a-time sequencing exists to prevent. Exits non-zero so
# Cronicle marks the duplicate failed and the double-trigger stays visible.
LOCKFILE="/run/lock/weekly-updates.lock"
# Append, never truncate: `9>` would blank the holder's PID before we read it.
exec 9>>"$LOCKFILE" || { echo "weekly-updates: cannot open $LOCKFILE" >&2; exit 1; }
if ! flock -n 9; then
  log ""
  log "=== Weekly updates REFUSED: $(date) ==="
  log "Another instance is already running (lock $LOCKFILE held by PID $(cat "$LOCKFILE" 2>/dev/null || echo '?')) — exiting."
  exit 1
fi
# The lock lives on fd 9; the file content is only a breadcrumb for the message
# above. Separate fd so the truncate cannot disturb the lock.
printf '%s\n' "$$" > "$LOCKFILE"

log ""
log "=== Weekly updates started: $(date) ==="
[ "$DRY_RUN" -eq 1 ] && log "MODE: dry-run (build + dry-activate only, nothing is switched)"
[ "$NO_GATE" -eq 1 ] && log "MODE: health gating DISABLED"
log "Order: ${HOSTS[*]}"

SSH_OPTS=(-o ConnectTimeout=15 -o BatchMode=yes)
KCTL=(ssh "${SSH_OPTS[@]}" aws sudo k3s kubectl)

# The node hosting the Cronicle pod gets the same treatment worker2 gets, and
# for the same reason: Cronicle is what dials this script over ssh, so
# rebooting its node from the rolling loop severs the run mid-flight. That is
# not theoretical — it killed the 2026-08-09 run (pod on vega, exit 255
# at the reboot, remote script SIGHUP'd after the appliances but before the
# summary and the heartbeat) and, going back, the 2026-08-03 run shows the
# same signature. It cost one run in two and each time left the fleet
# half-updated with nothing pushed to Kuma.
# It is rebooted at the very END instead, deferred by a minute so this script
# exits and Cronicle records the result first (the worker2 pattern below).
CRONICLE_NODE=$("${KCTL[@]}" get pod -n cronicle -l app=cronicle \
  -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null | tr -d '[:space:]')
if [ -n "$CRONICLE_NODE" ]; then
  log "Cronicle pod is on $CRONICLE_NODE — its reboot is deferred to the end of the run"
else
  log "WARNING: could not locate the Cronicle pod's node; if it is in the list"
  log "         above, this run may be severed mid-reboot (see comment in script)"
fi
CRONICLE_REBOOT=""

# vmHosts (modules/vm-host.nix): the hosts that carry `vm-move`, between which
# a running VM can be moved live. Asked, not listed, so a host that becomes
# (or stops being) a vmHost needs no edit here.
VM_HOSTS=()
for h in "${ALL_HOSTS[@]}"; do
  ssh -n "${SSH_OPTS[@]}" "$h" 'test -x /run/current-system/sw/bin/vm-move' 2>/dev/null \
    && VM_HOSTS+=("$h")
done
log "vmHosts (guests are moved off before a reboot): ${VM_HOSTS[*]:-none}"

# Pods that are neither Running-and-fully-ready nor Completed.
#
# A FAILED JOB POD IS NOT COUNTED. It is a finished attempt, not a workload
# that is down: it stays in Error forever, and the next scheduled run is the
# real signal (Kuma watches those — deadman-heartbeat, iac-gate, the audits).
# On 2026-10-20 three CronJob pods failed at 12:30 because luna, then the only
# CoreDNS node, had just rebooted; the 12:40 runs succeeded, but the 12:30
# corpses were still there, so the gate blamed worker4 and stopped the run
# with four kernels pending. Job pods still Pending or Running keep counting.
# The label selector instead of an ownerReferences jsonpath because KCTL goes
# through ssh, and a remote shell globs brackets.
unhealthy_pods() {
  local failed_jobs
  failed_jobs=$("${KCTL[@]}" get pods -A -l batch.kubernetes.io/job-name \
    --field-selector=status.phase=Failed --no-headers 2>/dev/null | awk '{print $1"/"$2}')
  "${KCTL[@]}" get pods -A --no-headers 2>/dev/null | awk '
    { split($3, r, "/")
      if ($4 == "Completed" || $4 == "Succeeded") next
      if ($4 != "Running" || r[1] != r[2]) print $1"/"$2 }' \
    | grep -vxF -f <(printf '%s\n' "$failed_jobs") | sort
}

wait_node_ready() {
  local h="$1" waited=0
  while [ "$waited" -lt "$NODE_READY_TIMEOUT" ]; do
    case "$("${KCTL[@]}" get node "$h" --no-headers 2>/dev/null | awk '{print $2}')" in
      Ready|Ready,SchedulingDisabled) return 0 ;;
    esac
    sleep 10; waited=$((waited + 10))
  done
  return 1
}

# Succeeds once no pod is unhealthy that wasn't already unhealthy at baseline.
wait_pods_settled() {
  local baseline="$1" waited=0 new
  while [ "$waited" -lt "$PODS_SETTLE_TIMEOUT" ]; do
    new=$(comm -13 "$baseline" <(unhealthy_pods))
    if [ -z "$new" ]; then return 0; fi
    sleep 10; waited=$((waited + 10))
  done
  log "  new unhealthy pods still present after ${PODS_SETTLE_TIMEOUT}s:"
  echo "$new" | sed 's/^/    /' | tee -a "$LOGFILE"
  return 1
}

# ------------------------------------------------------------------ flake lock
# NOT updated here anymore (reconciled 2026-08-02): the 06:00 "Weekly IaC
# update PRs" job owns flake.lock — bump built and eval-tested on bob, PR
# opened, review is the gate, merge is the deploy (comin). This script used
# to ALSO push a lock bump directly to master at 07:00, racing that PR with
# an untested lock; that path is gone.

# -------------------------------------------------------- baseline pod health
BASELINE=$(mktemp); trap 'rm -f "$BASELINE"' EXIT
if [ "$NO_GATE" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  unhealthy_pods > "$BASELINE"
  if [ -s "$BASELINE" ]; then
    log ""
    log "Pre-existing unhealthy pods (baselined, will not trip the gate):"
    sed 's/^/  /' "$BASELINE" | tee -a "$LOGFILE"
  fi
else
  : > "$BASELINE"
fi


# Report which libvirt guests a host reboot will take down, and whether each
# comes back on its own. The reboot loop reasons about HOSTS; guests are
# invisible to it, and that gap is easy to misread — bob hosts worker3 and
# coquille, so "reboot bob" silently means "reboot the Claude Code console
# too". It is handled (worker3 cold-starts via libvirt-guests, coquille is
# managedsave'd and restored by a dedicated unit), but nothing said so, and an
# operator watching the log had no way to tell a handled guest from one that
# would simply stay down. Reporting only; nothing here changes behaviour.
# Since 2026-10-20 it runs AFTER evacuate_guests, so it lists what stayed.
log_guests() {
  local h="$1" g auto unit guests
  guests=$(ssh "${SSH_OPTS[@]}" "$h" \
    'command -v virsh >/dev/null 2>&1 && sudo virsh list --state-running --name 2>/dev/null' \
    2>/dev/null | grep -v '^[[:space:]]*$')
  [ -z "$guests" ] && return 0
  for g in $guests; do
    auto=$(ssh "${SSH_OPTS[@]}" "$h" "sudo virsh dominfo $g 2>/dev/null | awk -F: '/^Autostart/{gsub(/ /,\"\",\$2); print \$2}'" 2>/dev/null)
    # vm-always-on (modules/vm-host.nix) replaced the per-VM vm-suspend-<vm>
    # units on 2026-10-19; its description names the VMs it keeps.
    unit=$(ssh -n "${SSH_OPTS[@]}" "$h" "systemctl show -p Description --value vm-always-on 2>/dev/null" 2>/dev/null)
    if grep -qw -- "$g" <<<"$unit"; then
      log "    guest $g: RAM saved and restored by vm-always-on — returns with its state"
    elif [ "$auto" = "enable" ]; then
      log "    guest $g: autostart enabled — cold-starts on boot"
    elif ssh "${SSH_OPTS[@]}" "$h" 'systemctl is-enabled libvirt-guests 2>/dev/null | grep -q enabled' 2>/dev/null; then
      log "    guest $g: cold-starts via libvirt-guests"
    else
      log "    guest $g: *** WILL NOT RETURN — start it by hand after this reboot ***"
    fi
  done
}

# Move every guest that can move off a vmHost before it reboots, live, with
# `vm-move` (disk included; coquille takes ~7 min). Until 2026-10-20 a reboot
# simply took its guests down: coquille and win11 were saved to disk and
# frozen for the whole reboot, and vega took worker3 AND worker4 down at once
# — two k3s nodes the loop never cordoned or waited for. A guest with a
# passed-through device (the arcades) cannot move and goes down with the host,
# as before; log_guests says what it will do.
#
# TARGET ORDER: a peer that needs no reboot (or already had it) first, so the
# guest lands once; failing that, the pending peer that reboots LAST, so it
# moves at most once more. vm-move itself refuses a target without the RAM,
# quickly and before any copy, so the next candidate is simply tried.
vm_targets() { # vm_targets <host> -> candidate peers, best first
  local h="$1" p i
  for p in "${VM_HOSTS[@]}"; do
    [ "$p" = "$h" ] && continue
    case "${RESULT[$p]:-}" in ok|"rebooted ok") echo "$p" ;; esac
  done
  for (( i=${#VM_HOSTS[@]}-1; i>=0; i-- )); do
    p="${VM_HOSTS[$i]}"
    [ "$p" = "$h" ] && continue
    # Not the Cronicle host either: its reboot is deferred to the very end,
    # after its own guests have left, and would take a newcomer down with it.
    case "${RESULT[$p]:-}" in ok|"rebooted ok"|UNREACHABLE|"reboot deferred"*) ;; *) echo "$p" ;; esac
  done
}

# >>> vm-placement (extracted as is by scripts/tests/weekly-placement-test.sh)
# Move one running guest, live. 0 only when it has left its source.
move_guest() { # move_guest <from> <guest> <to>
  local from="$1" g="$2" t="$3"
  log "    guest $g: moving live to $t (vm-move)"
  ssh -n "${SSH_OPTS[@]}" "$from" "sudo vm-move $g $t" >>"$LOGFILE" 2>&1
  # vm-move runs in a systemd unit that outlives this ssh session: if the
  # session dropped, the move may still be copying. Never reboot under it.
  for _ in $(seq 1 120); do
    ssh -n "${SSH_OPTS[@]}" "$from" "systemctl list-units --no-legend --state=active 'vm-move-$g-*'" \
      2>/dev/null | grep -q . || break
    sleep "${VM_MOVE_POLL:-15}"
  done
  if [ "$(ssh -n "${SSH_OPTS[@]}" "$from" "sudo virsh domstate $g" 2>/dev/null)" != running ]; then
    log "    guest $g: now runs on $t"
    return 0
  fi
  log "    guest $g: not moved to $t (see vm-move above)"
  return 1
}

running_guests() { # running_guests <host>
  ssh -n "${SSH_OPTS[@]}" "$1" 'sudo virsh list --state-running --name' 2>/dev/null \
    | grep -v '^[[:space:]]*$'
}

# Returns 1 if a guest that could have moved is still on the host.
evacuate_guests() { # evacuate_guests <host>
  local h="$1" g t guests moved left=0
  printf '%s\n' "${VM_HOSTS[@]}" | grep -qxF "$h" || return 0
  guests=$(running_guests "$h")
  for g in $guests; do
    if [[ " ${PINNED_VMS[*]} " == *" $g "* ]]; then
      log "    guest $g: stays on $h by choice — goes down with it"
      continue
    fi
    if ssh -n "${SSH_OPTS[@]}" "$h" "sudo virsh dumpxml $g | grep -q '<hostdev'" 2>/dev/null; then
      log "    guest $g: has a passed-through device, cannot move — goes down with $h"
      continue
    fi
    moved=0
    for t in $(vm_targets "$h"); do
      if move_guest "$h" "$g" "$t"; then moved=1; break; fi
    done
    if [ "$moved" -eq 0 ]; then
      log "    guest $g: *** could not be moved — goes down with $h ***"
      left=1
    fi
  done
  return "$left"
}

# THE WAY BACK (2026-11-29). The evacuations only ever moved guests away. That
# Sunday ended with five of them (38 GiB of 46) piled on luna; the arcade step
# then started an 8 GiB VM there, the kernel ran out of memory and killed the
# console VM, and every job Cronicle runs on it failed for a day. So the run
# notes where each guest was before it touched anything and moves it back once
# the reboots are done.
declare -A HOME_OF=()
record_placement() {
  local h g
  for h in "${VM_HOSTS[@]}"; do
    for g in $(running_guests "$h"); do HOME_OF[$g]="$h"; done
  done
  log "placement before the reboots:$(for g in "${!HOME_OF[@]}"; do printf ' %s@%s' "$g" "${HOME_OF[$g]}"; done)"
}

where_runs() { # where_runs <guest> -> the vmHost running it, or nothing
  local h
  for h in "${VM_HOSTS[@]}"; do
    running_guests "$h" | grep -qxF "$1" && { echo "$h"; return 0; }
  done
  return 1
}

# Guests leaving ARCADE_HOST go first: they free the room the others, and the
# arcades after them, need. A second pass retries what the first could not fit.
# A guest whose home is the deferred (Cronicle) host stays where it is: that
# host reboots once this run is over and would take the newcomer down.
restore_placement() {
  local g home now pass left=()
  [ "${#HOME_OF[@]}" -gt 0 ] || return 0
  log ""
  log "--- moving guests back to where they were ---"
  for pass in 1 2 3; do
    left=()
    for g in $(printf '%s\n' "${!HOME_OF[@]}" | sort); do
      home="${HOME_OF[$g]}"
      now=$(where_runs "$g") || continue   # not running anywhere: already reported
      [ "$now" = "$home" ] && continue
      case "${RESULT[$home]:-}" in
        ok|"rebooted ok") ;;
        *) [ "$pass" -eq 1 ] && log "    guest $g: stays on $now — $home is '${RESULT[$home]:-not processed}'"
           continue ;;
      esac
      if [ "$pass" -eq 1 ] && [ "$now" != "$ARCADE_HOST" ]; then left+=("$g"); continue; fi
      move_guest "$now" "$g" "$home" || left+=("$g")
    done
    [ "${#left[@]}" -eq 0 ] && return 0
  done
  for g in "${left[@]}"; do
    log "    guest $g: *** could not be moved back to ${HOME_OF[$g]} ***"
    flag "vm-restore:$g"
  done
  return 1
}

# Starting an arcade pins all of its memory at once (VFIO). Ask first: both what
# the host reports available AND what is left once every running guest has taken
# its full size — a guest that was just moved in has not touched all of its yet.
ARCADE_HEADROOM_KIB="${ARCADE_HEADROOM_KIB:-6291456}"   # 6 GiB for the host and its pods
arcade_has_room() { # arcade_has_room <vm> ; logs why not
  local vm="$1" out need avail total committed
  out=$(ssh -n "${SSH_OPTS[@]}" "$ARCADE_HOST" "
    virsh -c qemu:///system dominfo $vm | awk '/^Max memory:/ {print \"need\", \$3}'
    awk '/^MemTotal:/ {print \"total\", \$2} /^MemAvailable:/ {print \"avail\", \$2}' /proc/meminfo
    for g in \$(virsh -c qemu:///system list --state-running --name); do
      virsh -c qemu:///system dominfo \$g | awk '/^Max memory:/ {print \"guest\", \$3}'
    done" 2>/dev/null)
  need=$(awk '$1=="need"{print $2}' <<<"$out")
  total=$(awk '$1=="total"{print $2}' <<<"$out")
  avail=$(awk '$1=="avail"{print $2}' <<<"$out")
  committed=$(awk '$1=="guest"{s+=$2} END{print s+0}' <<<"$out")
  if [ -z "$need" ] || [ -z "$total" ] || [ -z "$avail" ]; then
    log "$vm: cannot read the memory of $ARCADE_HOST — not starting it"; return 1
  fi
  if [ $(( avail - need )) -lt "$ARCADE_HEADROOM_KIB" ] \
     || [ $(( total - committed - need )) -lt "$ARCADE_HEADROOM_KIB" ]; then
    log "$vm: not enough memory on $ARCADE_HOST (needs $(( need / 1048576 )) GiB + $(( ARCADE_HEADROOM_KIB / 1048576 )) of headroom; available $(( avail / 1048576 )), running guests hold $(( committed / 1048576 )) of $(( total / 1048576 ))) — not starting it"
    return 1
  fi
}
# <<< vm-placement

# --------------------------------------------------------- rolling reboots
# comin deploys pushed commits but never reboots, so kernel updates pile up
# staged-but-not-booted (8/9 hosts on 2026-08-02). Convergence is verified
# daily by the nixos-iac drift check (Kuma 42) — this section only handles
# the reboots: hosts whose booted kernel/initrd differs from the activated
# one are rebooted ONE AT A TIME, least critical first, control plane last,
# gated on node Ready + no new unhealthy pods. Cordon during the blink; no
# drain (a reboot blink does not evict pods, and several are node-pinned).
declare -A RESULT
FAILED=0
ABORTED=""

# A failure that is not a host's line in the summary gets a name here. The
# summary used to list hosts only, so a run turned red by an appliance read
# "every host ok" above "One or more hosts need attention" and pushed a bare
# "failed": from 2026-09-27 to 2026-10-22 the Voice PE step failed every week
# (automatron refused the bastion's key) and the red was blamed on bob's
# deferred reboot — the only line in the summary that was not plainly "ok".
FLAGGED=()
flag() { # flag <name> — counts as a failure, and says which
  case " ${FLAGGED[*]} " in *" $1 "*) ;; *) FLAGGED+=("$1") ;; esac
  FAILED=1
}
for h in "${HOSTS[@]}"; do
  if ! ssh "${SSH_OPTS[@]}" "$h" true 2>/dev/null; then
    RESULT[$h]="UNREACHABLE"; continue
  fi
  if ssh "${SSH_OPTS[@]}" "$h" '[ "$(readlink /run/booted-system/kernel 2>/dev/null)$(readlink /run/booted-system/initrd 2>/dev/null)" = "$(readlink /run/current-system/kernel 2>/dev/null)$(readlink /run/current-system/initrd 2>/dev/null)" ]' 2>/dev/null; then
    RESULT[$h]="ok"
  else
    RESULT[$h]="reboot pending"
  fi
done

if [ "$DRY_RUN" -eq 0 ] && [ "$SKIP_REBOOTS" -eq 0 ]; then
  printf '%s\n' "${RESULT[@]}" | grep -qx "reboot pending" && record_placement
  for h in "${HOSTS[@]}"; do
    [ "${RESULT[$h]}" = "reboot pending" ] || continue
    # never reboot the node running Cronicle from inside the loop — that is
    # the ssh session driving this script. Deferred to after the heartbeat.
    if [ "$h" = "$CRONICLE_NODE" ]; then
      CRONICLE_REBOOT="$h"
      RESULT[$h]="reboot deferred (hosts Cronicle)"
      log ""
      log "--- $h: kernel reboot DEFERRED to end of run (hosts the Cronicle pod) ---"
      # Its guests move now, while there is a session to report a failure to;
      # the deferred reboot itself runs after the heartbeat.
      evacuate_guests "$h" || flag "vm-move:$h"
      log_guests "$h"
      continue
    fi
    log ""
    log "--- $h: kernel reboot ---"
    evacuate_guests "$h" || flag "vm-move:$h"
    log_guests "$h"
    "${KCTL[@]}" cordon "$h" >>"$LOGFILE" 2>&1
    ssh "${SSH_OPTS[@]}" "$h" 'sudo systemctl reboot' >>"$LOGFILE" 2>&1
    sleep 45
    if ! wait_node_ready "$h"; then
      RESULT[$h]="REBOOT FAILED (not Ready)"
      log "$h: did NOT return Ready within ${NODE_READY_TIMEOUT}s — STOPPING reboots, node left cordoned for safety"
      FAILED=1; break
    fi
    "${KCTL[@]}" uncordon "$h" >>"$LOGFILE" 2>&1
    if ! wait_pods_settled "$BASELINE"; then
      RESULT[$h]="rebooted, CLUSTER REGRESSED"
      log "$h: new unhealthy pods after reboot — STOPPING further reboots"
      FAILED=1; break
    fi
    RESULT[$h]="rebooted ok"
    log "$h: rebooted, Ready, pods settled"
  done
  restore_placement
elif [ "$SKIP_REBOOTS" -eq 1 ]; then
  log "Kernel reboots SKIPPED (--skip-reboots)"
fi

# ---------------------------------------- on-demand gaming VMs (arcade1/2)
# arcade1/arcade2 are libvirt VMs on ARCADE_HOST, NOT k3s nodes — so they are
# handled here, apart from the k3s-gated loop above (cordon + Ready would make
# no sense and would hang the run). They do not autostart and, being OFF most
# of the time, only ever applied their comin update (compiling the NVIDIA
# kernel module takes 10-20 min at full CPU, then a reboot) at the moment
# somebody sat down to play: choppy sound, stutter, a reboot before the game
# (2026-11-07). So the weekly run now WAKES them, lets comin finish, reboots
# them if the next-boot system differs from the booted one, and shuts down the
# ones it started. A VM found already running (someone is playing) is only
# waited on and, if needed, rebooted — never shut down.
# Starting goes through plain `virsh start`: luna's libvirt qemu hook does the
# game-mode cordon/uncordon and the BMC fans by itself.
ARCADE_COMIN_TIMEOUT="${ARCADE_COMIN_TIMEOUT:-2700}"   # 45 min for comin to build+deploy
ARCADE_VIRSH=(ssh -n "${SSH_OPTS[@]}" "$ARCADE_HOST" virsh -c qemu:///system)

# comin is done when its newest build is the deployed commit and the deployer
# has reached a verdict (idle host: both "Commit ID" lines equal). "failed" is
# accepted on purpose: a live switch often ends status 4 over a unit that
# cannot restart mid-update (fwupd-refresh, daemon 2.1.9 vs client 2.1.8,
# 2026-11-07); the new system is built and staged, and the reboot below
# is what settles it.
arcade_comin_settled() {
  local out b d
  out=$(ssh -n "${SSH_OPTS[@]}" "$1" 'comin status' 2>/dev/null) || return 1
  grep -qE 'Deployment (succeeded|failed)' <<<"$out" || return 1
  grep -qE 'Build started' <<<"$out" && ! grep -qE '^ +Built ' <<<"$out" && return 1
  b=$(awk '/Commit ID/{print $3; exit}' <<<"$out")
  d=$(awk '/Commit ID/{x=$3} END{print x}' <<<"$out")
  [ -n "$b" ] && [ "$b" = "$d" ]
}
# >>> arcade-wait (extracted as is by scripts/tests/weekly-placement-test.sh)
# What an arcade last answered, kept so a failure can say WHY. On 2026-12-06 both
# arcades were declared "never came up": the ssh log on arcade1 shows 60
# connections in 10 minutes, one every 10 s, all accepted -- the guests were up
# since 07:06 -- yet `systemctl is-system-running` never printed running or
# degraded, and this function threw its answer away (2>/dev/null | grep -q).
declare -A ARC_LAST=()
arcade_ssh_up() {
  local out err rc
  err=$(mktemp)
  out=$(ssh "${SSH_OPTS[@]}" "$1" 'systemctl is-system-running' 2>"$err"); rc=$?
  ARC_LAST[$1]="ssh rc=$rc, state='${out:0:40}', stderr='$(head -c 160 "$err" | tr '\n' ' ')'"
  rm -f "$err"
  grep -qE 'running|degraded' <<<"$out"
}
arcade_wait_up() {
  local i
  for i in $(seq 1 "${ARC_UP_TRIES:-60}"); do arcade_ssh_up "$1" && return 0; sleep "${ARC_UP_SLEEP:-10}"; done
  log "$1: no 'running' or 'degraded' after ${ARC_UP_TRIES:-60} tries; last answer: ${ARC_LAST[$1]:-none}"
  return 1
}
# <<< arcade-wait

if [ "$DRY_RUN" -eq 0 ] && [ -z "$ABORTED" ]; then
  declare -A ARC_STARTED=()
  # 1. wake the ones that are off (both at once: the builds then overlap)
  for h in "${ONDEMAND_VMS[@]}"; do
    st=$("${ARCADE_VIRSH[@]}" domstate "$h" 2>/dev/null | tr -d '\r')
    case "$st" in
      running) log "$h: already running (in use?) — will not be shut down" ;;
      "shut off")
        if ! arcade_has_room "$h"; then RESULT[$h]="NOT STARTED (memory)"; FAILED=1; continue; fi
        log "--- $h: starting it so comin can update it before the next game ---"
        if "${ARCADE_VIRSH[@]}" start "$h" >>"$LOGFILE" 2>&1; then ARC_STARTED[$h]=1
        else RESULT[$h]="START FAILED"; FAILED=1; log "$h: virsh start failed"; fi ;;
      *) RESULT[$h]="state unknown ($st)"; FAILED=1; log "$h: cannot read its state on $ARCADE_HOST" ;;
    esac
  done
  # 2. one at a time: wait for comin, reboot into the new system if needed
  for h in "${ONDEMAND_VMS[@]}"; do
    [ -n "${RESULT[$h]:-}" ] && continue
    if ! arcade_wait_up "$h"; then
      RESULT[$h]="NO SSH after start"; FAILED=1; log "$h: never came up"; continue
    fi
    waited=0
    until arcade_comin_settled "$h"; do
      if [ "$waited" -ge "$ARCADE_COMIN_TIMEOUT" ]; then break; fi
      sleep 30; waited=$((waited + 30))
    done
    if ! arcade_comin_settled "$h"; then
      RESULT[$h]="COMIN NOT SETTLED after ${ARCADE_COMIN_TIMEOUT}s"; FAILED=1
      log "$h: comin still busy/failed after ${ARCADE_COMIN_TIMEOUT}s — left as is"; continue
    fi
    log "$h: comin settled after ${waited}s"
    # Compare the booted system with the one comin built and deployed (its
    # last "Outpath" in `comin status`): catches kernel, NVIDIA module and
    # userspace library changes, and works whether comin switched or staged.
    if [ "$SKIP_REBOOTS" -eq 0 ] && ssh -n "${SSH_OPTS[@]}" "$h" \
         't=$(comin status 2>/dev/null | awk "/Outpath/{x=\$2} END{print x}"); [ -n "$t" ] && [ "$(readlink -f /run/booted-system)" != "$(readlink -f "$t")" ]' 2>/dev/null; then
      log "--- $h: reboot into the updated system ---"
      ssh "${SSH_OPTS[@]}" "$h" 'sudo systemctl reboot' >>"$LOGFILE" 2>&1
      sleep 30
      if arcade_wait_up "$h"; then RESULT[$h]="rebooted ok"; log "$h: rebooted, ssh back"
      else RESULT[$h]="REBOOT FAILED (no ssh)"; FAILED=1; log "$h: did NOT return after reboot"; continue; fi
    else
      RESULT[$h]="ok"
    fi
  done
  # 3. put back the ones we woke
  for h in "${!ARC_STARTED[@]}"; do
    case "${RESULT[$h]:-}" in "ok"|"rebooted ok") ;; *) continue ;; esac   # failed ones stay up for inspection
    log "--- $h: updated, shutting it down again ---"
    "${ARCADE_VIRSH[@]}" shutdown --mode agent "$h" >>"$LOGFILE" 2>&1
    off=0
    for _ in $(seq 1 24); do
      [ "$("${ARCADE_VIRSH[@]}" domstate "$h" 2>/dev/null | tr -d '\r')" = "shut off" ] && { off=1; break; }
      sleep 10
    done
    if [ "$off" -eq 1 ]; then RESULT[$h]="updated, shut down again"
    else RESULT[$h]="SHUTDOWN TIMEOUT (still running)"; FAILED=1; log "$h: still running 4 min after shutdown"; fi
  done
elif [ "$DRY_RUN" -eq 1 ]; then
  for h in "${ONDEMAND_VMS[@]}"; do RESULT[$h]="${RESULT[$h]:-dry-run}"; done
fi

# ------------------------------------ docker host: RETIRED 2026-08-17
# The registry Pi is gone. It hosted the private registry on an NFS share
# from the QNAP; that share wedged on 2026-08-12 and the client never
# recovered, so the registry served 503 for five days unnoticed AND hung
# this script at "activating the configuration" on 2026-08-16 until
# Cronicle killed the run at three hours — taking that week's appliance
# updates with it. The registry now runs on worker2 against local NVMe
# (hosts/worker2/configuration.nix), so there is no push-deploy target
# here any more and no network filesystem in the path.
# ---------------------------------------------------------- worker2 (bastion, self)
# The bastion is worker2 now - a NixOS fleet member that comin deploys like
# everyone else, so the old coquille apt section is gone. What remains is
# what the rolling loop above cannot do for the host the script runs on:
# generation housekeeping (keeps the boot stick lean) and the same
# booted-vs-staged kernel check, self-applied at the very end of the run,
# after the Kuma heartbeat (the coquille pattern, NixOS-flavored).
if [ "$DRY_RUN" -eq 0 ]; then
  log ""
  log "--- worker2 (bastion) housekeeping ---"
  if sudo nix-collect-garbage --delete-older-than 30d >>"$LOGFILE" 2>&1; then
    log "worker2: nix generations >30d collected"
  else
    log "worker2: nix-collect-garbage FAILED"; flag worker2-gc
  fi
  COQ_REBOOT=0
  BOOTED="$(readlink /run/booted-system/kernel)$(readlink /run/booted-system/initrd)"
  CURRENT="$(readlink /run/current-system/kernel)$(readlink /run/current-system/initrd)"
  if [ "$BOOTED" != "$CURRENT" ]; then
    if [ "$SKIP_REBOOTS" -eq 0 ]; then
      log "worker2: staged kernel/initrd differs from booted - will self-reboot at end of run"
      COQ_REBOOT=1
    else
      log "worker2: staged kernel differs from booted - reboot SKIPPED (--skip-reboots)"
    fi
  fi
fi

# --------------------------------------------------------------- appliances
# Deterministic appliance updates — converted from the Claude-driven runbook
# on 2026-08-02; no agent in the execution loop. Each section logs, flags
# FAILED on error, and moves on. pfSense is last: its upgrade can reboot the
# firewall, which blinks DNS/WAN for everything (including this script's own
# outbound checks).
if [ "$SKIP_APPLIANCES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ -z "$ABORTED" ]; then
  log ""
  log "--- Appliance updates (Home Assistant, QNAP, UniFi, pfSense) ---"

  # ---- Home Assistant: install every pending update entity ----
  HA_TOKEN="$(/usr/local/bin/kp-get 'Home Assistant Token')"
  if [ -n "$HA_TOKEN" ]; then
    PENDING=$(curl -sk -m 20 -H "Authorization: Bearer $HA_TOKEN" https://172.16.10.34/api/states \
      | python3 -c 'import json,sys
for s in json.load(sys.stdin):
    if s["entity_id"].startswith("update.") and s["state"]=="on" and s["attributes"].get("latest_version"):
        print(s["entity_id"])' 2>/dev/null)
    [ -z "$PENDING" ] && log "HA: no pending updates"
    for ent in $PENDING; do
      log "HA: installing $ent"
      curl -sk -m 30 -X POST -H "Authorization: Bearer $HA_TOKEN" -H "Content-Type: application/json" \
        -d "{\"entity_id\": \"$ent\"}" https://172.16.10.34/api/services/update/install >/dev/null 2>&1
      HA_ST=""
      for i in $(seq 1 40); do   # up to 20 min; OS updates reboot the appliance
        sleep 30
        HA_ST=$(curl -sk -m 10 -H "Authorization: Bearer $HA_TOKEN" "https://172.16.10.34/api/states/$ent" 2>/dev/null \
          | python3 -c 'import json,sys; s=json.load(sys.stdin); print("busy" if s["attributes"].get("in_progress") else s["state"])' 2>/dev/null)
        [ "$HA_ST" = "off" ] && break
      done
      if [ "$HA_ST" = "off" ]; then log "HA: $ent done"
      else log "HA: $ent did NOT finish cleanly (last state: ${HA_ST:-unreachable})"; flag ha; fi
    done
  else
    log "HA: could not fetch token — SKIPPED"; flag ha
  fi

  # ---- QNAP: firmware CHECK-ONLY, QPKG apps ----
  # Never apply NAS firmware here: a firmware update reboots the NAS, which
  # serves every NFS PV in the cluster (2026-07-26 incident). Supervised only.
  # By address, like the Plex switch of modules/bastion.nix: the NAS keeps its
  # own name out of this repository.
  QNAP_HOST=admin@172.16.10.65
  QNAP_PW="$(/usr/local/bin/kp-get 'Qnap (claudecode)')"
  QNAP_SID=$(ssh -o ConnectTimeout=10 "$QNAP_HOST" "qcli -l user=claudecode pw='$QNAP_PW'" 2>/dev/null | grep 'sid is' | awk '{print $3}')
  if [ -n "$QNAP_SID" ]; then
    QNAP_FW=$(ssh -o ConnectTimeout=10 "$QNAP_HOST" "qcli_firmwareupdate -c sid=$QNAP_SID" 2>/dev/null)
    echo "$QNAP_FW" >>"$LOGFILE"
    if echo "$QNAP_FW" | grep -q 'up-to-date'; then
      log "QNAP: firmware up to date"
    else
      log "QNAP: FIRMWARE UPDATE AVAILABLE — apply in a supervised window, NOT here"
      ntfy_alert "QNAP firmware update available" \
        "The NAS offers a firmware update. A NAS reboot kills cluster NFS - apply in a supervised window, never unattended." \
        "warning,floppy_disk" 
    fi
    ssh -o ConnectTimeout=10 "$QNAP_HOST" '/sbin/qpkg_cli -U --immediate' >>"$LOGFILE" 2>&1
    # upgradeStatus = 0 means UPGRADABLE (other values = current)
    QNAP_UPG=$(ssh -o ConnectTimeout=10 "$QNAP_HOST" '/sbin/qpkg_cli -G all' 2>/dev/null | python3 -c '
import sys,re
name=None
for l in sys.stdin:
    m=re.match(r"\[(.+)\]",l.strip())
    if m: name=m.group(1)
    if "upgradeStatus = 0" in l and name: print(name)' 2>/dev/null)
    if [ -n "$QNAP_UPG" ]; then
      log "QNAP: QPKGs still upgradable (App Center policy is notify-only): $(echo "$QNAP_UPG" | tr '\n' ' ')"
    else
      log "QNAP: all QPKGs current"
    fi
  else
    log "QNAP: login failed — SKIPPED"; flag qnap
  fi

  # ---- UniFi: controller restart (:latest / pullPolicy Always), then AP firmware ----
  # Do NOT touch the mongo sidecar — the database is pinned intentionally.
  if ssh -o ConnectTimeout=10 aws 'sudo k3s kubectl -n unifi rollout restart deployment/unifi && sudo k3s kubectl -n unifi rollout status deployment/unifi --timeout=180s' >>"$LOGFILE" 2>&1; then
    log "UniFi: controller restarted on :latest"
  else
    log "UniFi: controller rollout FAILED"; flag unifi
  fi
  # `rollout status` returns when the Deployment reports Available, but the
  # controller's Java app accepts TCP well before it serves /api/login — on
  # 2026-08-09 the login fired 3 s after the rollout and failed, which tripped
  # FAILED=1 on a morning where every host, appliance and update was fine (the
  # AP was `upgradable: false` all along). Retry into the cold controller
  # instead of judging it on the first answer.
  UNIFI_PW="$(/usr/local/bin/kp-get 'UniFi Controller (automation)')"
  UNIFI_JAR=$(mktemp)
  AP_UPG=""
  for _try in 1 2 3 4 5 6; do
    printf '{"username":"admin","password":"%s"}' "$UNIFI_PW" | \
      curl -sk -m 20 -c "$UNIFI_JAR" -H "Content-Type: application/json" --data @- \
      https://172.16.10.134:8443/api/login >/dev/null 2>&1
    AP_UPG=$(curl -sk -m 20 -b "$UNIFI_JAR" https://172.16.10.134:8443/api/s/default/stat/device 2>/dev/null \
      | python3 -c 'import json,sys
for d in json.load(sys.stdin).get("data",[]):
    if d.get("mac")=="f0:9f:c2:30:d0:4e": print("yes" if d.get("upgradable") else "no")' 2>/dev/null)
    case "$AP_UPG" in yes|no) break ;; esac
    [ "$_try" -lt 6 ] && sleep 15
  done
  case "$AP_UPG" in
    yes)
      curl -sk -m 20 -b "$UNIFI_JAR" -X POST -H "Content-Type: application/json" \
        -d '{"cmd":"upgrade","mac":"f0:9f:c2:30:d0:4e"}' \
        https://172.16.10.134:8443/api/s/default/cmd/devmgr >/dev/null 2>&1
      log "UniFi: AP firmware upgrade triggered" ;;
    no)  log "UniFi: AP firmware current" ;;
    # A controller that will not answer after 90 s blocks nothing: the AP keeps
    # serving on the firmware it has, and next week asks again. Say so loudly,
    # but do not paint the whole run red — a red weekly run should mean an
    # update did not land, not that one optional check could not be made.
    *)   log "UniFi: could not query AP state after 6 tries — SKIPPED (not fatal)" ;;
  esac
  rm -f "$UNIFI_JAR"

  # ---- Voice PE satellites: rebuild + OTA when nixpkgs esphome is newer ----
  # The two custom-build satellites (fr-CA "Ok Bob" microWakeWord) have no OTA
  # update entity, so nothing else updates them. Weekly: compare each device
  # firmware (HA device registry) to the esphome version packaged in nixpkgs
  # (build host: bob, which is dual-homed onto VLAN50 with the devices).
  # One at a time; a failed flash leaves ESP32 OTA rollback to save the device.
  #
  # nixpkgs gives the VERSION; the official image of that version does the
  # BUILD. From 2026.8 ESPHome installs its own ESP-IDF toolchain — prebuilt,
  # dynamically linked cmake & co. — and NixOS cannot run those ("Could not
  # start dynamically linked executable"), so `nix shell nixpkgs#esphome -c
  # esphome run` can no longer compile anything (found 2026-10-23, the first
  # run that reached the build since 2026-09-27). The image carries the
  # toolchain. Root-run docker (ludorl82 is not in the docker group on bob),
  # host network so OTA reaches VLAN50, the wake-word models at the absolute
  # /config/models path the YAMLs name.
  ESPHOME_VER=$(ssh "${SSH_OPTS[@]}" bob "nix --extra-experimental-features \"nix-command flakes\" shell nixpkgs#esphome -c esphome version" 2>/dev/null | awk "{print \$2}")
  if [ -z "$ESPHOME_VER" ]; then
    log "VoicePE: could not resolve esphome from nixpkgs on bob — SKIPPED"; flag voicepe
  else
    VOICE_SYNCED=0
    # RÉSERVE (2026-11-08) : appareils débranchés mais gardés, config intacte
    # dans ha-iac. On ne les reconstruit pas (ils étaient la cause de
    # « also failed: ha voicepe »). Pour en remettre un en service : le
    # retirer de cette liste (README de ha-iac, « Voice PE de réserve »).
    VOICE_PE_RESERVE="home-assistant-voice-09f27f"
    for VDEV in home-assistant-voice-0a482a home-assistant-voice-09f27f; do
      VSHORT=${VDEV##*-}
      case " $VOICE_PE_RESERVE " in
        *" $VDEV "*) log "VoicePE $VSHORT: en réserve (débranché) — ignoré"; continue ;;
      esac
      VSW=$(curl -sk -m 15 -X POST -H "Authorization: Bearer $HA_TOKEN" -H "Content-Type: application/json" \
        -d "{\"template\": \"{{ device_attr(device_id('assist_satellite.home_assistant_voice_${VSHORT}_satellite_assist'), 'sw_version') }}\"}" \
        https://172.16.10.34/api/template 2>/dev/null | awk "{print \$1}")
      if [ -z "$VSW" ]; then log "VoicePE $VSHORT: cannot read firmware version — SKIPPED"; flag voicepe; continue; fi
      if [ "$VSW" = "$ESPHOME_VER" ] || [ "$(printf '%s\n%s\n' "$VSW" "$ESPHOME_VER" | sort -V | tail -1)" != "$ESPHOME_VER" ]; then
        log "VoicePE $VSHORT: current ($VSW, nixpkgs has $ESPHOME_VER)"; continue
      fi
      # automatron answers the bastion's key with ONE forced command,
      # /data/iac/voice-pe-source.sh (ha-iac): "host <device>", "esphome" or
      # "models", nothing else. Until that key was there, every ssh below
      # was refused and read as "no host in HA config entries" — the refusal
      # went to /dev/null. It goes to the log now.
      VHOST=$(ssh -o ConnectTimeout=10 automatron "host $VDEV" 2>>"$LOGFILE" | grep -xE '[0-9]+(\.[0-9]+){3}')
      if [ -z "$VHOST" ]; then log "VoicePE $VSHORT: automatron gave no IP (see the ssh error above; key + voice-pe-source.sh in ha-iac) — SKIPPED"; flag voicepe; continue; fi
      if [ "$VOICE_SYNCED" -eq 0 ]; then
        ssh -o ConnectTimeout=10 automatron esphome 2>>"$LOGFILE" \
          | ssh "${SSH_OPTS[@]}" bob "mkdir -p ~/.esphome-weekly && sudo rm -rf ~/.esphome-weekly/* && tar xzf - -C ~/.esphome-weekly" \
          && VOICE_SYNCED=1 || { log "VoicePE: config sync automatron->bob FAILED"; flag voicepe; break; }
        # the yamls reference /config/models/ok_bob.json by absolute path —
        # mirror automatron:/config/models to the same path on bob
        ssh -o ConnectTimeout=10 automatron models 2>>"$LOGFILE" \
          | ssh "${SSH_OPTS[@]}" bob "sudo mkdir -p /config && sudo tar xzf - -C /config" \
          || { log "VoicePE: wake-word model sync FAILED"; flag voicepe; break; }
      fi
      log "VoicePE $VSHORT: $VSW -> $ESPHOME_VER, building on bob + OTA to $VHOST"
      if ssh "${SSH_OPTS[@]}" bob "cd ~/.esphome-weekly && sudo docker run --rm --network host -v \$PWD:/config -v /config/models:/config/models:ro ghcr.io/esphome/esphome:$ESPHOME_VER run --no-logs $VDEV.yaml --device $VHOST" >>"$LOGFILE" 2>&1; then
        VNEW=""
        for i in $(seq 1 10); do
          sleep 30
          VNEW=$(curl -sk -m 15 -X POST -H "Authorization: Bearer $HA_TOKEN" -H "Content-Type: application/json" \
            -d "{\"template\": \"{{ device_attr(device_id('assist_satellite.home_assistant_voice_${VSHORT}_satellite_assist'), 'sw_version') }}\"}" \
            https://172.16.10.34/api/template 2>/dev/null | awk "{print \$1}")
          [ "$VNEW" = "$ESPHOME_VER" ] && break
        done
        if [ "$VNEW" = "$ESPHOME_VER" ]; then log "VoicePE $VSHORT: upgraded to $VNEW and back online"
        else log "VoicePE $VSHORT: flashed but not confirmed back on $ESPHOME_VER (reads '$VNEW')"; flag voicepe; break; fi
      else
        log "VoicePE $VSHORT: build/OTA FAILED — not touching the other device"; flag voicepe; break
      fi
    done
  fi

  # ---- pfSense: full upgrade authorized (decision 2026-08-02) — LAST ----
  # The router by its role alias, pinned in the bastion's known hosts
  # (modules/bastion.nix).
  PF_HOST=routeur.tptpt.in
  PF_CHECK=$(ssh -o ConnectTimeout=10 -l admin "$PF_HOST" "pfSense-upgrade -c" 2>&1)
  echo "$PF_CHECK" >>"$LOGFILE"
  if echo "$PF_CHECK" | grep -Eqi 'up.to.date|no updates? available'; then
    log "pfSense: up to date"
  elif echo "$PF_CHECK" | grep -Eq '\.b\.|[Bb]eta|RC[0-9]|devel'; then
    log "pfSense: only a BETA/RC build is offered — the update branch is set to beta."
    log "pfSense: NOT auto-installing pre-release firmware; switch the branch to stable (System > Update)."
    flag pfsense
  elif echo "$PF_CHECK" | grep -Eqi 'available|will be upgraded'; then
    log "pfSense: upgrade available — launching detached (firewall may reboot)"
    ssh -o ConnectTimeout=10 -l admin "$PF_HOST" "nohup pfSense-upgrade -y > /root/pfsense-upgrade.log 2>&1 &" >>"$LOGFILE" 2>&1
    PF_OK=0
    for i in $(seq 1 40); do   # up to 20 min
      sleep 30
      if ssh -o ConnectTimeout=8 -o BatchMode=yes -l admin "$PF_HOST" "pfSense-upgrade -c" 2>/dev/null \
           | grep -Eqi 'up.to.date|no updates? available'; then PF_OK=1; break; fi
    done
    if [ "$PF_OK" -eq 1 ]; then
      PF_VERIFY=""
      getent hosts cronicle.tptpt.in >/dev/null 2>&1 || PF_VERIFY="${PF_VERIFY}DNS "
      curl -sm 10 https://one.one.one.one >/dev/null 2>&1 || PF_VERIFY="${PF_VERIFY}WAN "
      ssh -o ConnectTimeout=8 -l admin "$PF_HOST" "ifconfig | grep -q 2607:" 2>/dev/null || PF_VERIFY="${PF_VERIFY}IPv6-PD "
      ssh -o ConnectTimeout=8 -l admin "$PF_HOST" "tail -5 /root/pfsense-upgrade.log" >>"$LOGFILE" 2>&1
      if [ -z "$PF_VERIFY" ]; then
        log "pfSense: upgraded and verified (DNS, WAN, IPv6 PD all OK)"
      else
        log "pfSense: upgraded but post-checks FAILED: ${PF_VERIFY}— investigate"; flag pfsense
      fi
    else
      log "pfSense: DID NOT come back clean within 20 min — may need the physical console"; flag pfsense
    fi
  else
    log "pfSense: unrecognized pfSense-upgrade -c output — NOT acting, see log"; flag pfsense
  fi
elif [ -n "$ABORTED" ]; then
  log ""
  log "Appliance updates SKIPPED — fleet run aborted at $ABORTED"
fi

# ------------------------------------------------- hand-pinned versions check
# k3s and the NVIDIA driver are the two things nixos-iac pins BY HAND
# (pins.nix, since 2026-10-01 — see its header for why each one cannot ride
# flake.lock). They are bumped together, so they nag together: ONE ntfy alert
# listing whatever is behind, never two.
#   k3s    — the pin against upstream's stable channel.
#   NVIDIA — the pin against `production` in the nixpkgs flake.lock points at,
#            because that is where the bump copies its five fields from.
# The pins and the lock's nixpkgs revision are baked in at build time by
# modules/bastion.nix; run straight from a checkout, the placeholder is left
# and the check says so instead of guessing.
PINS_JSON="@pinsJson@"
if [ "$DRY_RUN" -eq 0 ]; then
  if [ -r "$PINS_JSON" ]; then
    PIN_K3S=$(jq -r .k3s "$PINS_JSON")
    PIN_NVIDIA=$(jq -r .nvidia "$PINS_JSON")
    PIN_REV=$(jq -r .nixpkgsRev "$PINS_JSON")
    K3S_LATEST=$(curl -sm 15 -o /dev/null -w "%{redirect_url}" https://update.k3s.io/v1-release/channels/stable | awk -F/ '{print $NF}')
    K3S_LATEST=${K3S_LATEST#v}   # the channel answers v1.36.3+k3s1; pins.nix has no v
    NVIDIA_PROD=$(curl -sfm 20 "https://raw.githubusercontent.com/NixOS/nixpkgs/${PIN_REV}/pkgs/os-specific/linux/nvidia-x11/default.nix" \
      | python3 -c 'import re,sys; m=re.search(r"production = generic \{\s*version = \"([^\"]+)\"", sys.stdin.read()); print(m.group(1) if m else "")' 2>/dev/null)
    # Informational: a pin merged but not yet deployed to the server shows here.
    K3S_RUNNING=$(ssh "${SSH_OPTS[@]}" aws 'k3s --version 2>/dev/null' | awk '{print $3}' | head -1)
    log "pins: k3s pinned $PIN_K3S (aws runs ${K3S_RUNNING:-?}, upstream stable ${K3S_LATEST:-?}); NVIDIA pinned $PIN_NVIDIA (nixpkgs ${PIN_REV:0:7} production ${NVIDIA_PROD:-?})"
    newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$2" ]; }
    BEHIND=""
    if [ -z "$K3S_LATEST" ] || [ -z "$NVIDIA_PROD" ]; then
      log "pins: version check FAILED (k3s upstream='$K3S_LATEST' nvidia production='$NVIDIA_PROD')"; flag pins
    fi
    [ -n "$K3S_LATEST" ] && newer "$PIN_K3S" "$K3S_LATEST" && BEHIND="${BEHIND}k3s $PIN_K3S -> $K3S_LATEST (upstream stable). "
    [ -n "$NVIDIA_PROD" ] && newer "$PIN_NVIDIA" "$NVIDIA_PROD" && BEHIND="${BEHIND}NVIDIA $PIN_NVIDIA -> $NVIDIA_PROD (nixpkgs production at ${PIN_REV:0:7}). "
    if [ -n "$BEHIND" ]; then
      log "pins: behind — $BEHIND"
      ntfy_alert "Hand pins to bump (nixos-iac pins.nix)" \
        "${BEHIND}Both live in nixos-iac pins.nix: bump them in one PR (aws first by hand), then reboot the GPU hosts, bob last." \
        "arrow_up,pushpin"
    else
      log "pins: current"
    fi
  else
    log "pins: version check FAILED (no pins file '$PINS_JSON' — run from the store, not a checkout)"; flag pins
  fi
fi

# ------------------------------------------------------- NFS sanity check
# The failure mode worth catching: a fresh NFSv4 mount hangs while everything
# else looks fine. That is what a NAS reboot (or an NFS service toggle) leaves
# behind, and pods only discover it when they next restart.
NFS_STATUS="not checked"
if [ "$DRY_RUN" -eq 0 ]; then
  log ""
  log "--- NFS sanity check (fresh NFSv4 mount) ---"
  NFS_PROBE_HOST="${NFS_PROBE_HOST:-stella}"
  if ssh "${SSH_OPTS[@]}" "$NFS_PROBE_HOST" \
       'sudo mkdir -p /mnt/.nfs-probe && sudo timeout 25 mount -t nfs -o vers=4.1 172.16.10.65:/k8s /mnt/.nfs-probe' \
       >>"$LOGFILE" 2>&1; then
    NFS_STATUS="ok"
    log "NFSv4 mounts fine from $NFS_PROBE_HOST"
    ssh "${SSH_OPTS[@]}" "$NFS_PROBE_HOST" 'sudo umount -l /mnt/.nfs-probe; sudo rmdir /mnt/.nfs-probe' >>"$LOGFILE" 2>&1
  else
    NFS_STATUS="FAILED"
    flag nfs
    log "WARNING: a fresh NFSv4 mount FAILED from $NFS_PROBE_HOST."
    log "  The NAS may be serving v3 only. Symptom: pods stick in ContainerCreating"
    log "  with mount.nfs in D-state, while running pods look fine until they restart."
    log "  Fix: in the NAS UI, untick NFSv4, Appliquer, re-tick, Appliquer — then"
    log "  force-unmount stale mounts on affected nodes and restart NFS-backed pods."
    ssh "${SSH_OPTS[@]}" "$NFS_PROBE_HOST" 'sudo rmdir /mnt/.nfs-probe 2>/dev/null' >>"$LOGFILE" 2>&1
  fi
fi

# ------------------------------------------------------------------ summary
log ""
log "--- Summary ---"
log "flake.lock: managed by the 06:00 PR job"
log "NFSv4 health: $NFS_STATUS"
BAD=()
for h in "${HOSTS[@]}"; do
  r="${RESULT[$h]:-not checked}"
  # a deferred reboot is a healthy outcome, not a failure — it is verified by
  # next week's kernel check and, in between, by the node's own k3s monitor
  case "$r" in ok|"rebooted ok"|"reboot deferred (hosts Cronicle)") : ;; *) FAILED=1; BAD+=("$h") ;; esac
  printf '  %-10s %s\n' "$h" "$r" | tee -a "$LOGFILE"
done
# On-demand gaming VMs: woken, updated by comin, rebooted if needed and shut
# down again by the block above; "updated, shut down again" is the healthy end.
for h in "${ONDEMAND_VMS[@]}"; do
  r="${RESULT[$h]:-not checked}"
  case "$r" in ok|"rebooted ok"|"updated, shut down again"|"dry-run") : ;; *) FAILED=1; BAD+=("$h") ;; esac
  printf '  %-10s %s\n' "$h" "$r" | tee -a "$LOGFILE"
done
[ "${#FLAGGED[@]}" -gt 0 ] && log "  also failed: ${FLAGGED[*]} (see above)"
if [ -n "$ABORTED" ]; then
  log ""
  log "RUN ABORTED at $ABORTED — remaining hosts were left untouched on purpose."
  log "Investigate before re-running; the fleet is now in a mixed state."
  FAILED=1
fi
WHAT=("${BAD[@]}" "${FLAGGED[@]}")
[ "$FAILED" -eq 1 ] && log "Needs attention: ${WHAT[*]:-see above} — see $LOGFILE"
log "=== Weekly updates finished: $(date) ==="
# ------------------------------------------------------- kuma heartbeat
# Push monitor "weekly-updates" (id 44, 8-day window): up = clean run,
# down = failures/abort. A hung or dead job alerts via missed heartbeat.
# Not from a --dry-run: it reboots nothing, so the hosts it finds pending
# still read "reboot pending" and it would push DOWN (2026-09-27: a dry run
# at 11:48 turned the morning's "pending" into a fresh "down" alert). A
# rehearsal observes; it does not report to monitoring.
# The heartbeat is the last thing the run does, and the run's own pfSense
# upgrade can leave the network flapping for a couple of minutes (2026-12-13:
# the clean run's "up" beat landed at 07:35:43, the WAN/WG monitors were down
# 07:36-07:38, and the Kuma monitor stayed on the previous "down" for a week).
# So retry, and say in the log if the beat never got through.
kuma_push() {
  local url="$1" n
  for n in 1 2 3 4 5 6; do
    if curl -fsS -m 10 "$url" >/dev/null 2>&1; then
      [ "$n" -gt 1 ] && log "Kuma: heartbeat delivered on attempt $n"
      return 0
    fi
    sleep 30
  done
  log "Kuma: heartbeat NOT delivered after 6 attempts — the monitor will not reflect this run"
  return 1
}
KUMA_WEEKLY_URL=$(cat /run/agenix/kuma-weekly-updates 2>/dev/null || true)
if [ "$DRY_RUN" -eq 1 ]; then
  log "Kuma: dry-run, no heartbeat pushed"
elif [ "$FAILED" -eq 0 ]; then
  kuma_push "${KUMA_WEEKLY_URL}?status=up&msg=OK&ping="
else
  # Name what failed, so the monitor's own message answers "why red?":
  # failed:voicepe, failed:aws,pins. Names are [a-z0-9:-] — no encoding.
  KMSG=$(IFS=,; echo "failed:${WHAT[*]}")
  [ -n "$ABORTED" ] && KMSG="aborted+at+$ABORTED"
  kuma_push "${KUMA_WEEKLY_URL}?status=down&msg=${KMSG}&ping="
fi

# The Cronicle node reboots after the heartbeat too, and deferred by a minute
# so this script exits and Cronicle records the run BEFORE the pod dies with
# the node. Ungated on purpose: nothing is left to gate, and there is no
# session left to report a failed gate to. If it does not come back, its k3s
# node monitor says so within minutes and next week's kernel check finds the
# reboot still pending.
if [ -n "$CRONICLE_REBOOT" ] && [ "$DRY_RUN" -eq 0 ]; then
  log "$CRONICLE_REBOOT: deferred kernel reboot in 1 minute (hosts the Cronicle pod driving this run)"
  ssh "${SSH_OPTS[@]}" "$CRONICLE_REBOOT" \
    'sudo shutdown -r +1 "weekly-updates deferred kernel reboot"' >>"$LOGFILE" 2>&1
fi

# The bastion reboots itself LAST — after the heartbeat, so a boot failure
# shows up as a missed heartbeat next week, and after everything else since
# this kills the console container and this very script's session.
if [ "${COQ_REBOOT:-0}" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
  log "worker2: self-rebooting in 1 minute for the staged kernel (k3s node blinks; probes cover it)"
  sudo shutdown -r +1 "weekly-updates kernel reboot" >>"$LOGFILE" 2>&1
fi

exit $FAILED
