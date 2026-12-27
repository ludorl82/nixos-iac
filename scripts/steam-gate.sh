# steam-gate: Steam runs only while this arcade is in game mode (the taint
# `jeu` on its own k3s node, scripts/arcade-ctl.sh), so that nobody plays next
# to the voice pods by forgetting the switch.
#
# Closing Remote Play's ports is not enough (tried on 2026-12-27): Steam also
# opens an "indirect connection" to its clients through Valve's servers, from
# the inside, and they went on offering the arcade.
#
# Runs on the arcade as root (modules/arcade-node.nix), wrapped by
# writeShellApplication. Watches the node with the kubelet's own credentials,
# which may read that one node. Steam itself is the player's user unit
# steam-arcade (modules/arcade-desktop.nix), which starts with the session
# only when $FLAG exists.
#
# A game in progress is not killed: Steam is closed once it has ended. Unless
# the node carries the annotation jeu-coupe (`arcade-ctl stop-now`, the night):
# then the game is cut with Steam, at once (Ludo, 2026-12-27: their games save
# by themselves). It gets a SIGTERM, then TimeoutStopSec to end.
# Until the node has been read, nothing is touched and Steam does not start.
# When the API is lost later, the last known state stays.
NODE=${1:?usage: steam-gate <node> <user>}
PLAYER=${2:?usage: steam-gate <node> <user>}
KUBECONFIG_FILE=${STEAM_GATE_KUBECONFIG:-/var/lib/rancher/k3s/agent/kubelet.kubeconfig}
FLAG=${STEAM_GATE_FLAG:-/run/steam-gate/open}
RETRY_S=${STEAM_GATE_RETRY_S:-5}
GAME_POLL_S=${STEAM_GATE_GAME_POLL_S:-15}

steam_unit() { systemctl --user --machine="$PLAYER@" "$1" --no-block steam-arcade.service; }
# Steam starts every game under `reaper SteamLaunch AppId=<n>`.
game_running() { pgrep -u "$PLAYER" -f 'SteamLaunch AppId=' >/dev/null; }

cut=""          # not empty: do not wait for the end of a game
state=unknown   # open, closing (a game is still running), closed

open_steam() {
  : > "$FLAG"
  # No session yet: the unit will start with it, the flag is there.
  steam_unit start || echo "steam not started now (no session yet?)"
  state=open; echo "game mode on: steam started"
}

close_steam() {
  rm -f "$FLAG"
  if [ -z "$cut" ] && game_running; then
    [ "$state" = closing ] || echo "game mode off, but a game is running: steam closes after it"
    state=closing; return 0
  fi
  steam_unit stop || true   # no session: nothing to stop
  state=closed; echo "game mode off: steam closed${cut:+, without waiting for a game}"
}

while true; do
  # One line per change of the node: "[" the taint keys "]" then the value of
  # jeu-coupe. The brackets keep
  # "no taint" apart from "nothing read". read's timeout (status over 128) is
  # what looks again at a game that was running.
  while true; do
    rc=0; keys=""
    read -r -t "$GAME_POLL_S" keys || rc=$?
    if [ "$rc" -gt 128 ]; then
      [ "$state" != closing ] || close_steam
      continue
    fi
    [ "$rc" = 0 ] || break
    case "$keys" in
      "["*"]"*) ;;
      *) continue ;;
    esac
    cut=${keys#*"]"}
    keys=${keys#"["}
    case " ${keys%%"]"*} " in
      *" jeu "*) [ "$state" = open ] || open_steam ;;
      *) [ "$state" = closed ] || close_steam ;;
    esac
  done < <(kubectl --kubeconfig="$KUBECONFIG_FILE" get node "$NODE" --watch \
             -o 'jsonpath=[{.spec.taints[*].key}]{.metadata.annotations.jeu-coupe}{"\n"}' 2>/dev/null || true)
  [ "$state" != closing ] || close_steam
  sleep "$RETRY_S"
done
