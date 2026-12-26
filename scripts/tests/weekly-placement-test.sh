#!/usr/bin/env bash
# Tests for the vm-placement block of scripts/weekly-updates.sh: where
# the guests go back after the reboots, and whether an arcade may start.
#
# The block is cut out of the real script between its markers and run against a
# fake ssh whose fleet is a directory: $ROOT/<host>/<guest> holds the guest's
# size in KiB. 2026-11-29: five guests left piled on luna, an arcade started
# there, and the kernel killed the console VM.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/wkplace-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
say() { printf '\n== %s\n' "$*"; }
ok()  { printf '  ok   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n' "$*"; failed=$((failed+1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 — wanted '$3', got '$2'"; }
has() { grep -qF -- "$2" "$ROOT/log" && ok "$1" || bad "$1 — log lacks '$2'"; }

sed -n '/^# >>> vm-placement/,/^# <<< vm-placement/p;/^# >>> arcade-wait/,/^# <<< arcade-wait/p' "$SCRIPTS/weekly-updates.sh" > "$ROOT/block.sh"
grep -q '^restore_placement()' "$ROOT/block.sh" || { echo "vm-placement block not found" >&2; exit 1; }

G=1048576
PINNED_VMS=(win11)
LOGFILE="$ROOT/log"; SSH_OPTS=(); VM_HOSTS=(luna stella vega bob); ARCADE_HOST=luna; VM_MOVE_POLL=0
declare -A RESULT
log()  { echo "$*" >> "$ROOT/log"; }
flag() { echo "$1" >> "$ROOT/flags"; }
vm_targets() { :; }

# ssh <host> <command>
ssh() {
  while [[ ${1:-} == -* ]]; do shift; done
  local h="$1" cmd="$2" g t
  case "$cmd" in
    "systemctl is-system-running")   # the arcade answers whatever $ROOT/arcade-answer holds
      [ -s "$ROOT/arcade-err" ] && cat "$ROOT/arcade-err" >&2
      cat "$ROOT/arcade-answer" 2>/dev/null; return "$(cat "$ROOT/arcade-rc" 2>/dev/null || echo 0)" ;;
  esac
  case "$cmd" in
    *"virsh list --state-running"*) [[ $cmd == *dominfo* ]] || { ls "$ROOT/fleet/$h"; return 0; } ;;
  esac
  case "$cmd" in
    "sudo vm-move "*)
      read -r _ _ g t <<<"$cmd"; echo "$g $h>$t" >> "$ROOT/moves"
      [ -e "$ROOT/refuse-$t" ] && return 1
      mv "$ROOT/fleet/$h/$g" "$ROOT/fleet/$t/$g" ;;
    "systemctl list-units"*) : ;;
    "sudo virsh dumpxml "*) return 1 ;;   # no passed-through device
    "sudo virsh domstate "*) g=${cmd##* }; [ -e "$ROOT/fleet/$h/$g" ] && echo running || echo "shut off" ;;
    *dominfo*)  # the memory question
      echo "need $(( 8 * G ))"
      echo "total $(( 46 * G ))"; echo "avail $(( $(cat "$ROOT/avail") * G ))"
      for g in "$ROOT/fleet/$h"/*; do [ -e "$g" ] && echo "guest $(cat "$g")"; done ;;
    *) echo "fake ssh: unhandled $*" >&2; return 2 ;;
  esac
}
# shellcheck disable=SC1091
. "$ROOT/block.sh"

place() { echo $(( $3 * G )) > "$ROOT/fleet/$1/$2"; }
reset() {
  rm -rf "$ROOT/fleet" "$ROOT/log" "$ROOT/moves" "$ROOT/flags" "$ROOT"/refuse-*
  mkdir -p "$ROOT"/fleet/{luna,stella,vega,bob}; : > "$ROOT/log"; : > "$ROOT/moves"; : > "$ROOT/flags"
  HOME_OF=(); RESULT=([luna]="rebooted ok" [stella]="rebooted ok" [vega]="ok" [bob]="rebooted ok")
}

say "guests go back where they were, the ones leaving the arcade host first"
reset; place bob coquille 16; place stella win11 12; place luna worker4 4; place vega robin 2
record_placement
mv "$ROOT/fleet/bob/coquille" "$ROOT/fleet/luna/"; mv "$ROOT/fleet/stella/win11" "$ROOT/fleet/luna/"
mv "$ROOT/fleet/vega/robin" "$ROOT/fleet/bob/"
restore_placement; rc=$?
is "exit 0" "$rc" 0
is "coquille back on bob" "$(ls "$ROOT/fleet/bob")" "coquille"
is "win11 back on stella" "$(ls "$ROOT/fleet/stella")" "win11"
is "worker4 was never moved" "$(ls "$ROOT/fleet/luna")" "worker4"
is "robin back on vega" "$(ls "$ROOT/fleet/vega")" "robin"
is "the arcade host is freed first" "$(head -2 "$ROOT/moves" | awk '{print $2}' | cut -d'>' -f1 | sort -u)" "luna"
is "three moves, no more" "$(wc -l < "$ROOT/moves" | tr -d ' ')" 3

say "a pinned guest is not moved off its host, and is no failure"
reset; place luna win11 12
( vm_targets() { echo vega; }; evacuate_guests luna ); rc=$?
is "exit 0" "$rc" 0
is "no move" "$(cat "$ROOT/moves")" ""
has "it is said" "win11: stays on luna by choice"
reset; place luna worker4 4
( vm_targets() { echo vega; }; evacuate_guests luna )
is "the others still move" "$(cat "$ROOT/moves")" "worker4 luna>vega"

say "nothing moved: nothing to do"
reset; place bob coquille 16; record_placement; restore_placement
is "no move" "$(cat "$ROOT/moves")" ""

say "home is the deferred (Cronicle) host: the guest stays where it is"
reset; place vega robin 2; record_placement; mv "$ROOT/fleet/vega/robin" "$ROOT/fleet/bob/"
RESULT[vega]="reboot deferred (hosts Cronicle)"
restore_placement; rc=$?
is "no move towards a host about to reboot" "$(cat "$ROOT/moves")" ""
is "exit 0: expected, not a failure" "$rc" 0
has "and it says so" "guest robin: stays on bob"

say "home did not come back healthy: nothing is moved onto it"
reset; place bob coquille 16; record_placement; mv "$ROOT/fleet/bob/coquille" "$ROOT/fleet/luna/"
RESULT[bob]="REBOOT FAILED (not Ready)"
restore_placement
is "no move" "$(cat "$ROOT/moves")" ""

say "the way back refused: retried, then flagged by name"
reset; place bob coquille 16; record_placement; mv "$ROOT/fleet/bob/coquille" "$ROOT/fleet/luna/"
touch "$ROOT/refuse-bob"
restore_placement; rc=$?
is "exit 1" "$rc" 1
is "tried on each pass" "$(wc -l < "$ROOT/moves" | tr -d ' ')" 3
is "flagged" "$(cat "$ROOT/flags")" "vm-restore:coquille"

say "a guest that stopped running is left alone"
reset; place bob coquille 16; record_placement; rm "$ROOT/fleet/bob/coquille"
restore_placement; rc=$?
is "no move, exit 0" "$(cat "$ROOT/moves")$rc" "0"

say "an arcade starts when there is room"
reset; place luna worker4 4; echo 30 > "$ROOT/avail"
arcade_has_room arcade1; is "allowed" $? 0

say "2026-11-29: 38 GiB of guests on a 46 GiB host, 13 reported available"
reset; for g in "robin 2" "worker5 4" "win11 12" "worker4 4" "coquille 16"; do place luna ${g% *} ${g#* }; done
echo 13 > "$ROOT/avail"
arcade_has_room arcade1; is "refused" $? 1
has "and says why" "not enough memory on luna"

say "guests that have not touched their memory yet still count"
reset; place luna coquille 16; place luna win11 12; place luna worker4 4; place luna robin 2; echo 30 > "$ROOT/avail"
arcade_has_room arcade1; is "refused although 30 GiB read available" $? 1
reset; place luna coquille 16; place luna win11 12; place luna worker4 4; echo 30 > "$ROOT/avail"
arcade_has_room arcade1; is "exactly the headroom left: allowed" $? 0

say "available memory low although few guests: refused"
reset; place luna worker4 4; echo 12 > "$ROOT/avail"
arcade_has_room arcade1; is "refused" $? 1

say "arcade_wait_up: an arcade answering running or degraded is up"
export ARC_UP_TRIES=3 ARC_UP_SLEEP=0
ans() { printf '%s' "$1" > "$ROOT/arcade-answer"; echo "$2" > "$ROOT/arcade-rc"; printf '%s' "${3:-}" > "$ROOT/arcade-err"; : > "$ROOT/log"; }
ans running 0; arcade_wait_up arcade1; is "running" $? 0
ans degraded 1; arcade_wait_up arcade1; is "degraded (systemctl exits 1)" $? 0

say "2026-12-06: the connection works but the system is not running: the answer is kept and logged"
ans starting 1; arcade_wait_up arcade1; is "starting is not up" $? 1
has "the state is in the log" "state='starting'"
has "the exit code is in the log" "ssh rc=1"
has "after how many tries" "after 3 tries"
ans maintenance 1; arcade_wait_up arcade2; has "another state is told too" "state='maintenance'"
has "for the right arcade" "arcade2: no 'running'"

say "ssh itself failing: its error is kept"
ans "" 255 "ssh: connect to host arcade1 port 22: No route to host"; arcade_wait_up arcade1; is "ssh down is not up" $? 1
has "rc 255" "ssh rc=255"
has "the ssh error is quoted" "No route to host"

say "an arcade that answers in time after a few tries"
ssh_orig=$(declare -f ssh); echo 0 > "$ROOT/n"
ssh() { local n; n=$(( $(cat "$ROOT/n") + 1 )); echo "$n" > "$ROOT/n"; if [ "$n" -lt 3 ]; then echo starting; return 1; fi; echo running; return 0; }
: > "$ROOT/log"; arcade_wait_up arcade1; is "up on the third try" $? 0
nolog() { grep -qF -- "$1" "$ROOT/log" && bad "log has '$1'" || ok "nothing logged when it came up"; }; nolog "no 'running'"
eval "$ssh_orig"

printf '\n%s passed, %s failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
