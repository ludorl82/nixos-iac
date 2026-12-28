#!/usr/bin/env bash
# Tests for scripts/deploy-aws.sh. ssh is a stub that runs the command here,
# with stub nix/nix-store/systemd-run in front of PATH: no host is touched.
set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/deployaws-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
pass=0; failed=0
say() { printf '\n== %s\n' "$*"; }
ok()  { printf '  ok   %s\n' "$*"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n' "$*"; failed=$((failed+1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 — wanted '$3', got '$2'"; }
has() { case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1 — output lacks '$2': $OUT" ;; esac; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

export T="$ROOT"; export SYS=/nix/store/abc-nixos-system-aws-1
mkdir -p "$ROOT/bin" "$ROOT/home"
stub() { cat > "$ROOT/bin/$1"; chmod +x "$ROOT/bin/$1"; }
stub fakessh <<'S'
#!/usr/bin/env bash
[ "$1" = -n ] && shift
h=$1; shift; echo "$h: $*" >> "$T/calls"
[ -e "$T/down-$h" ] && exit 255
cd "$T/home" && HOST=$h PATH="$T/bin:$PATH" bash -c "$*"
S
stub nix <<'S'
#!/usr/bin/env bash
[ -e "$T/build-fails" ] && exit 1
[ -f src/flake.nix ] || exit 3
exit 0
S
stub readlink <<'S'
#!/usr/bin/env bash
case "$*" in *current-system*) cat "$T/current" ;; *) echo "$SYS" ;; esac
S
stub nix-store <<'S'
#!/usr/bin/env bash
case "$1" in
  -qR) printf '%s\n' /nix/store/a /nix/store/b "$SYS" ;;
  --check-validity)
    if [ "$2" = --print-invalid ]; then shift 2; for p in "$@"; do grep -qx "$p" "$T/store" || echo "$p"; done
    else grep -qx "$2" "$T/store"; fi ;;
  --realise) echo /nix/store/a >> "$T/store"; exit 1 ;;      # the cache has only a
  --export) shift; printf '%s\n' "$@" ;;
  --import) [ -e "$T/import-fails" ] && exit 1; cat >> "$T/store" ;;
esac
S
stub nixos-version <<'S'
#!/usr/bin/env bash
cat "$T/rev"
S
stub sudo <<'S'
#!/usr/bin/env bash
case "$1" in
  rm|nix-env) exit 0 ;;
  systemd-run) [ -e "$T/switch-hangs" ] || { [ -e "$T/switch-noop" ] || echo "$SYS" > "$T/current"; cat "$T/switch-rc" > "$T/rc"; } ;;
esac
S
stub cat <<'S'
#!/usr/bin/env bash
if [ "${1:-}" = /run/deploy-aws.rc ]; then exec /bin/cat "$T/rc"; fi
exec "$(PATH=/run/current-system/sw/bin:/usr/bin:/bin command -v cat)" "$@"
S
sed -i "s|exec /bin/cat|exec $(command -v cat)|; s|exec \"\$(PATH.*|exec $(command -v cat) \"\$@\"|" "$ROOT/bin/cat"
stub systemctl <<'S'
#!/usr/bin/env bash
[ ! -e "$T/k3s-down" ]
S

git -c init.defaultBranch=master init -q "$ROOT/work"
( cd "$ROOT/work" && printf '{"nodes":{"public":{"locked":{"rev":"newrev00"}}}}' > flake.lock && echo x > flake.nix \
  && git add -A && git commit -qm pin && git update-ref refs/remotes/origin/master HEAD )

reset() { rm -f "$ROOT"/{calls,rc,build-fails,import-fails,switch-hangs,switch-noop,k3s-down} "$ROOT"/down-* "$ROOT/state/last"
          echo oldrev00 > "$ROOT/rev"; echo /nix/store/old > "$ROOT/current"; echo 0 > "$ROOT/switch-rc"; : > "$ROOT/store"; }
run() { OUT=$(PIN_WORK="$ROOT/work" DEPLOY_AWS_STATE="$ROOT/state" DEPLOY_AWS_SSH="$ROOT/bin/fakessh" DEPLOY_AWS_BUILDERS="one two" \
        DEPLOY_AWS_WAIT=2 DEPLOY_AWS_POLL=0.2 bash "$SCRIPTS/deploy-aws.sh" "$@" 2>&1); RC=$?; }
last() { cut -d' ' -f1,2 "$ROOT/state/last" 2>/dev/null; }

say "deploy"
reset; run; is "exit 0" "$RC" 0; is "recorded" "$(last)" "ok newrev00"
is "aws runs the new system" "$(cat "$ROOT/current")" "$SYS"
has "only what the cache lacks is streamed" "2 paths from one"
is "nothing is evaluated on aws" "$(grep -c '^aws: .*nix-command' "$ROOT/calls")" 0

say "already there"
reset; echo newrev00 > "$ROOT/rev"; run; is "exit 0" "$RC" 0; is "recorded" "$(last)" "ok newrev00"
is "no builder is called" "$(grep -c '^one:' "$ROOT/calls")" 0

say "builders"
reset; touch "$ROOT/down-one"; run; is "the second one takes over" "$RC" 0; has "and is named" "building on two"
reset; touch "$ROOT/down-one" "$ROOT/down-two"; run; is "none: broken" "$RC" 1; is "recorded" "$(last)" "failed newrev00"

say "failures leave aws alone"
reset; touch "$ROOT/build-fails"; run; is "build" "$RC" 1; is "aws unchanged" "$(cat "$ROOT/current")" /nix/store/old
reset; touch "$ROOT/import-fails"; run; is "copy" "$RC" 1; is "aws unchanged" "$(cat "$ROOT/current")" /nix/store/old
is "no activation started" "$(grep -c systemd-run "$ROOT/calls")" 0

say "activation"
reset; touch "$ROOT/switch-hangs"; run; is "no result: broken" "$RC" 1; has "says so" "no result from the activation"
reset; echo 4 > "$ROOT/switch-rc"; run; is "a unit failed: broken" "$RC" 1; has "with the code" "exited 4"
reset; touch "$ROOT/switch-noop"; run; is "another system is running: broken" "$RC" 1
reset; touch "$ROOT/k3s-down"; run; is "k3s down: broken" "$RC" 1; is "recorded" "$(last)" "failed newrev00"

say "build only"
reset; run --build-only "$ROOT/work"; is "exit 0" "$RC" 0; is "aws is never called" "$(grep -c '^aws:' "$ROOT/calls")" 0

printf '\n%d passed, %d failed\n' "$pass" "$failed"
[ "$failed" = 0 ]
