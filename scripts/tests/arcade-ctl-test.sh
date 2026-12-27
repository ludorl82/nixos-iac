#!/usr/bin/env bash
# Tests for scripts/arcade-ctl.sh (game mode on the arcades), against a fake
# sudo: $ROOT/taint-<vm> is the node's jeu taint, $ROOT/unreadable makes the
# API unreachable, $ROOT/fan is the last fan mode sent.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/arcadectl-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
say() { printf '\n== %s\n' "$*"; }
ok()  { printf '  ok   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n' "$*"; failed=$((failed+1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 — wanted '$3', got '$2'"; }

mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/sudo" <<'FAKE'
#!/usr/bin/env bash
shift   # -n
case "$1" in
  k3s)
    shift 3   # kubectl --kubeconfig=...
    [ -e "$ROOT/unreadable" ] && exit 1
    case "$1 $2" in
      "get node") echo "node.kubernetes.io/x $( [ -e "$ROOT/taint-$3" ] && echo jeu )" ;;
      "annotate node") case "$4" in
          jeu-coupe=oui) echo "$( [ -e "$ROOT/taint-$3" ] && echo tainted || echo free )" > "$ROOT/cut-$3" ;;
          jeu-coupe-) rm -f "$ROOT/cut-$3" ;;
          *) exit 1 ;;
        esac ;;
      "taint node") case "$4" in
          jeu=actif:NoExecute) : > "$ROOT/taint-$3" ;;
          jeu:NoExecute-) rm "$ROOT/taint-$3" ;;
          *) exit 1 ;;
        esac ;;
    esac ;;
  virsh) cat "$ROOT/domstate" ;;
  ipmitool) echo "${!#}" > "$ROOT/fan" ;;
  *) echo "fake sudo: $*" >&2; exit 2 ;;
esac
FAKE
chmod +x "$ROOT/bin/sudo"
printf '#!/bin/sh\n' > "$ROOT/bin/logger"; chmod +x "$ROOT/bin/logger"
export ROOT ARCADE_PATH="$ROOT/bin"

run() { out=$(SSH_ORIGINAL_COMMAND="$1" bash "$SCRIPTS/arcade-ctl.sh" 2>&1); rc=$?; }
fan() { cat "$ROOT/fan" 2>/dev/null; }
reset() { rm -f "$ROOT"/taint-* "$ROOT"/cut-* "$ROOT/fan" "$ROOT/unreadable"; echo running > "$ROOT/domstate"; }

say "start and stop set and remove the taint, and drive the fans"
reset
run "status arcade1"; is "off at first" "$out" inactif
run "start arcade1"; is "start" "$rc" 0; is "full speed" "$(fan)" 0x01
run "status arcade1"; is "on" "$out" actif
run "start arcade1"; is "start twice" "$rc" 0
run "start arcade2"; run "stop arcade1"; is "the other still plays: full speed" "$(fan)" 0x01
run "stop arcade2"; is "both done: optimal" "$(fan)" 0x02
run "stop arcade2"; is "stop when off is fine" "$rc" 0

say "stop-now also asks for the game to be cut, stop does not"
reset
cut() { cat "$ROOT/cut-$1" 2>/dev/null || echo no; }
run "start arcade1"; run "stop arcade1"; is "stop: not cut" "$(cut arcade1)" no
run "start arcade1"; run "stop-now arcade1"; is "stop-now" "$rc" 0
is "asked before the taint goes" "$(cut arcade1)" tainted
run "status arcade1"; is "off" "$out" inactif; is "optimal" "$(fan)" 0x02
is "the other arcade is left alone" "$(cut arcade2)" no
run "start arcade1"; is "the next start forgets it" "$(cut arcade1)" no
run "stop arcade1"; run "stop-now arcade1"; is "off already: fine" "$rc" 0
is "off already: asked all the same" "$(cut arcade1)" free
: > "$ROOT/unreadable"; run "stop-now arcade1"; is "unreadable: fails" "$rc" 1

say "a VM that is not running is said"
reset; echo "shut off" > "$ROOT/domstate"; run "start arcade1"
[[ $out == *"not running"* ]] && ok "warned" || bad "no warning: $out"

say "an unreadable node is a failure, and the fans stay"
reset; : > "$ROOT/unreadable"
run "status arcade1"; is "status fails" "$rc" 1
run "stop arcade1"; is "stop fails" "$rc" 1
out=$(bash "$SCRIPTS/arcade-ctl.sh" --fans 2>&1); is "fans fails" "$?" 1
is "no fan command" "$(fan)" ""

say "only the four verbs on the two arcades"
reset
for c in "start win11" "reboot arcade1" "start arcade1 now" "--fans" ""; do
  run "$c"; is "refused: '$c'" "$rc" 1
done
is "nothing was touched" "$(ls "$ROOT" | grep -c -e taint -e cut -e '^fan$')" 0

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
