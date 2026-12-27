# steam-gate: Steam Remote Play answers on the network only while this arcade
# is in game mode (the taint `jeu` on its own k3s node, scripts/arcade-ctl.sh),
# so that nobody plays next to the voice pods by forgetting the switch.
#
# Runs on the arcade as root (modules/arcade-node.nix), wrapped by
# writeShellApplication. Watches the node with the kubelet's own credentials,
# which may read that one node.
#
# The gate is its own nftables table, ahead of every iptables chain: a
# firewall reload or kube-router cannot undo or reorder it. It drops
# established flows too: Steam clients keep their connection open, and would go
# on offering the arcade. A stream in progress is therefore cut when game mode
# goes off; the game itself keeps running.
#
# Closed until the node has been read once. When the API is lost later, the
# last known state stays.
NODE=${1:?usage: steam-gate <node>}
KUBECONFIG_FILE=${STEAM_GATE_KUBECONFIG:-/var/lib/rancher/k3s/agent/kubelet.kubeconfig}
RETRY_S=${STEAM_GATE_RETRY_S:-5}

close_gate() {
  nft -f - <<'NFT'
table inet steam-gate
delete table inet steam-gate
table inet steam-gate {
  chain input {
    type filter hook input priority -10; policy accept;
    iif "lo" accept
    tcp dport { 27036, 27037 } drop
    udp dport { 10400, 10401, 27031-27036 } drop
  }
}
NFT
}

open_gate() {
  nft -f - <<'NFT'
table inet steam-gate
delete table inet steam-gate
NFT
}

state=closed
close_gate
echo "closed until $NODE has been read"

while true; do
  # One line per change of the node, "[]" or the list of taint keys. The
  # brackets keep "no taint" apart from "nothing read".
  while read -r keys; do
    case "$keys" in
      "["*"]") ;;
      *) continue ;;
    esac
    keys=${keys#"["}
    case " ${keys%"]"} " in
      *" jeu "*) want=open ;;
      *) want=closed ;;
    esac
    [ "$want" = "$state" ] && continue
    if [ "$want" = open ]; then open_gate; else close_gate; fi
    state=$want
    echo "game mode changed: $state"
  done < <(kubectl --kubeconfig="$KUBECONFIG_FILE" get node "$NODE" --watch \
             -o 'jsonpath=[{.spec.taints[*].key}]{"\n"}' 2>/dev/null || true)
  sleep "$RETRY_S"
done
