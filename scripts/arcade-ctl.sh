#!/usr/bin/env bash
# Game mode on the arcades (run on luna, hosts/luna).
#
# The arcades are always on and are k3s GPU nodes. Game mode taints an arcade's
# node jeu=actif:NoExecute: its pods are evicted and the game has the card and
# the memory. Nothing here starts or stops a VM.
#
# Over SSH (Home Assistant's forced-command key, $SSH_ORIGINAL_COMMAND):
#   start  <arcade1|arcade2>   game mode on
#   stop   <arcade1|arcade2>   game mode off; a game in progress may finish
#   stop-now <arcade1|arcade2> game mode off and the game cut at once (the
#                              night, ha-iac). Says so to the arcade by the
#                              node annotation jeu-coupe, which steam-gate
#                              reads and the next start removes.
#   status <arcade1|arcade2>   prints "actif" or "inactif"
# `--fans` (a unit argument, never reachable over SSH) sets the BMC fan mode
# from the taints: full speed while any arcade is in game mode. The guests'
# cards sit behind vfio-pci, invisible to the board's thermal zones.
# /run/wrappers/bin FIRST: the only setuid sudo on NixOS.
export PATH="${ARCADE_PATH:-/run/wrappers/bin:/run/current-system/sw/bin}:$PATH"
set -u

kube() { sudo -n k3s kubectl --kubeconfig=/etc/rancher/k3s/admin.yaml "$@"; }

# 0 = in game mode, 1 = not, 2 = the node cannot be read.
game_mode() {
  local keys
  keys=$(kube get node "$1" -o 'jsonpath={.spec.taints[*].key}') || return 2
  case " $keys " in *" jeu "*) return 0 ;; esac
  return 1
}

# Unreadable: the mode is left as it is, and the failure is reported.
fans() {
  local vm rc mode=0x02   # 0x02 Optimal, 0x01 Full Speed (Supermicro X11)
  for vm in arcade1 arcade2; do
    game_mode "$vm"; rc=$?
    case "$rc" in
      0) mode=0x01 ;;
      2) [ "$mode" = 0x01 ] || mode=unknown ;;
    esac
  done
  [ "$mode" != unknown ] || { echo "fans: cannot read the arcades' nodes, left as they are" >&2; return 1; }
  sudo -n "${ARCADE_IPMITOOL:-ipmitool}" raw 0x30 0x45 0x01 "$mode" >/dev/null \
    || { echo "fans: ipmitool failed" >&2; return 1; }
}

if [ "${1:-}" = --fans ]; then fans; exit; fi

read -r action vm rest <<<"${SSH_ORIGINAL_COMMAND:-}"
case "${vm:-}" in arcade1|arcade2) ;; *) echo "denied: bad vm"; exit 1 ;; esac
[ -z "${rest:-}" ] || { echo "denied: too many arguments"; exit 1; }

case "${action:-}" in
  start)
    kube annotate node "$vm" jeu-coupe- >/dev/null || exit 1
    kube taint node "$vm" jeu=actif:NoExecute --overwrite || exit 1
    logger -t gamemode "$vm: game mode on" 2>/dev/null
    fans
    state=$(sudo -n virsh -c qemu:///system domstate "$vm" 2>/dev/null)
    [ "$state" = running ] || echo "warning: $vm is not running (${state:-state unknown})"
    ;;
  stop|stop-now)
    # Before the taint goes, so that the arcade never sees one without the
    # other; and also when it is gone: a game may still be finishing.
    if [ "$action" = stop-now ]; then
      kube annotate node "$vm" jeu-coupe=oui --overwrite || exit 1
    fi
    game_mode "$vm"; rc=$?
    case "$rc" in
      0) kube taint node "$vm" jeu:NoExecute- || exit 1
         logger -t gamemode "$vm: game mode off" 2>/dev/null ;;
      1) echo "$vm is not in game mode" ;;
      *) echo "cannot read the node $vm"; exit 1 ;;
    esac
    fans
    ;;
  status)
    game_mode "$vm"; rc=$?
    case "$rc" in
      0) echo actif ;;
      1) echo inactif ;;
      *) echo "cannot read the node $vm"; exit 1 ;;
    esac
    ;;
  *) echo "denied: bad action"; exit 1 ;;
esac
