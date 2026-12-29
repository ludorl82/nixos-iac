#!/usr/bin/env bash
# Offline test of modules/gpu-case-fans.py: made-up temperatures, a fake
# ipmitool that remembers the mode, a fake virsh. No card, no BMC, no guest.
set -uo pipefail
S="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../modules" && pwd)/gpu-case-fans.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/case-fans-test.XXXXXX"); trap 'rm -rf "$T"' EXIT
pass=0; failed=0
is() { if [ "$2" = "$3" ]; then printf '  ok   %s\n' "$1"; pass=$((pass+1)); else printf '  FAIL %s\n       wanted [%s] got [%s]\n' "$1" "$3" "$2"; failed=$((failed+1)); fi; }

cat > "$T/ipmitool" <<'F'
#!/usr/bin/env bash
# raw 0x30 0x45 0x00 = read the mode ; raw 0x30 0x45 0x01 <mode> = set it
[ -s "$T/busy" ] && { n=$(cat "$T/busy"); [ "$n" -gt 1 ] && echo $((n-1)) > "$T/busy" || : > "$T/busy"; echo busy >&2; exit 1; }
if [ "$4" = 0x00 ]; then echo " $(cat "$T/mode")"; else echo "${5#0x}" > "$T/mode"; echo "${5#0x}" >> "$T/sent"; fi
F
chmod +x "$T/ipmitool"; export T IPMITOOL="$T/ipmitool"

# run <temperatures> [step at which the BMC forgets its mode]: the modes sent.
run() {
  : > "$T/sent"; echo 02 > "$T/mode"
  python3 -I - "$S" "$1" "${2:-}" > "$T/log" 2>&1 <<'P'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("fans", sys.argv[1])
fans = importlib.util.module_from_spec(spec); spec.loader.exec_module(fans)
temps = [int(t) for t in sys.argv[2].split()]; forget = sys.argv[3]
now = [0]
def hottest():
    turn = now[0] // 10
    if turn >= len(temps): sys.exit(0)
    if forget and turn == int(forget): open(os.environ["T"] + "/mode", "w").write("00")
    return temps[turn]
def sleep(_): now[0] += 10
fans.watch(hottest, sleep, lambda: now[0])
P
  tr '\n' ' ' < "$T/sent" | sed 's/ $//'
}

is "cool: standard once, even if the BMC was left elsewhere" "$(run '40 45 50 60 69')" "00"
is "hot: 100 % at 70, once" "$(run '45 70 80 85')" "00 01"
is "started while hot" "$(run '80 80')" "01"
is "no flapping between the two thresholds" "$(run '45 72 68 60 59 69')" "00 01"
is "back to standard at 58" "$(run '45 72 59 58 50')" "00 01 00"
is "a BMC that dropped Full mode gets it again" "$(run '45 75 75 75 75 75 75 75' 3)" "00 01 01"
echo 2 > "$T/busy"
is "a busy BMC is asked again" "$(run '75 75 75 75')" "01"
echo 01 > "$T/mode"; python3 -I "$S" release > /dev/null
is "release gives the fans back" "$(cat "$T/mode")" "00"
echo 1 > "$T/busy"; python3 -I "$S" release > /dev/null 2>&1; is "a failed release says so" "$?" "1"

# --- cards passed through to guests, read by their agent ---
cat > "$T/virsh" <<'F'
#!/usr/bin/env bash
# $T/guest-<name>: a temperature, "off", or "mute" (runs, agent silent)
shift 2; state=$(cat "$T/guest-$2")
case "$1" in
  domstate) [ "$state" = off ] && echo "shut off" || echo running ;;
  qemu-agent-command)
    [ "$state" = mute ] && { echo "agent is not connected" >&2; exit 1; }
    case "$3" in
      *guest-exec-status*) printf '{"return":{"exitcode":0,"out-data":"%s","exited":true}}\n' "$(echo "$state" | base64)" ;;
      *) echo '{"return":{"pid":7}}' ;;
    esac ;;
esac
F
# What luna's `arcade-ctl --fans` does: Full in game mode, Optimal otherwise.
cat > "$T/restore" <<'F'
#!/usr/bin/env bash
m=02; [ -e "$T/game" ] && m=01; echo "$m" > "$T/mode"; echo "$m" >> "$T/sent"
F
chmod +x "$T/virsh" "$T/restore"; export VIRSH="$T/virsh"

# guests <"arcade1 arcade2" readings, one pair a turn>: the modes sent.
guests() {
  : > "$T/sent"; echo 02 > "$T/mode"
  RESTORE="$T/restore" python3 -I - "$S" "$@" > "$T/log" 2>&1 <<'P'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("fans", sys.argv[1])
fans = importlib.util.module_from_spec(spec); spec.loader.exec_module(fans)
cards, turns, now = fans.Guests(["arcade1", "arcade2"]), iter(sys.argv[2:]), [0]
def hottest():
    turn = next(turns, None)
    if turn is None: sys.exit(0)
    for name, state in zip(cards.names, turn.split()):
        open(f"{os.environ['T']}/guest-{name}", "w").write(state)
    return cards.hottest()
def sleep(_): now[0] += 10
fans.watch(hottest, sleep, lambda: now[0])
P
  tr '\n' ' ' < "$T/sent" | sed 's/ $//'
}

is "guests: the hotter of the two decides" "$(guests '45 45' '45 71' '45 80' '50 57')" "02 01 02"
is "guests: both off is cool" "$(guests 'off off' 'off off')" "02"
is "guests: one off does not hide the other" "$(guests 'off 45' 'off 75')" "02 01"
is "guests: one that boots changes nothing" "$(guests '45 45' 'mute 45' 'mute 45' '45 45')" "02"
is "guests: hot, then a missed reading: still at 100 %" "$(guests '45 45' '45 75' '45 mute' '45 75')" "02 01"
is "guests: silent for a minute counts as hot" "$(guests '45 45' 'mute 45' 'mute 45' 'mute 45' 'mute 45' 'mute 45' 'mute 45')" "02 01"
touch "$T/game"
is "guests: cooled in game mode, the fans stay at 100 %" "$(guests '45 45' '45 75' '45 50'; echo " mode=$(cat "$T/mode")")" "$(printf '01 01 01 mode=01')"
rm "$T/game"

echo "$pass ok, $failed failed"; [ "$failed" = 0 ]
