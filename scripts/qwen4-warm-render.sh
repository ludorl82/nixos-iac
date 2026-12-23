#!/usr/bin/env bash
# Gives bob the prompts qwen4's warm-up replays (hosts/bob: qwen4-warm).
#
# A caller's first request after its prompt has left llama-server's cache pays
# for reading it again (10 to 15 s). bob replays each caller's prompt to keep
# it there; this script, on the console,
# is where those prompts come from, because the console is where they can be
# produced exactly:
#
#   site.json        the site chat's system prompt, built by the Worker's own
#                    buildSystem() (cloudflare-iac, origin's default branch)
#                    from the grounding production publishes
#   opencode.json    OpenCode's main request (system prompt and tools), taken
#                    from a real `opencode run` pointed at a recording stand-in
#
# (Home Assistant's Bob has no body: bob asks Home Assistant itself.)
#
# A body is copied to bob only when it changed; otherwise its date is renewed,
# and bob's Kuma monitor 106 goes red when one is more than three hours old.
# Every hour at :01 (Cronicle, « Prompts de qwen4 ») and at the end of
# daily-bob-sync.sh: the site's prompt changes with every article and every
# change of the Worker, OpenCode's at midnight with the date it carries.
# It never fails its caller, unless asked to (--strict).
#
#   qwen4-warm-render.sh            # render, copy what changed
#   qwen4-warm-render.sh --dry-run  # render, say what would be copied
#   qwen4-warm-render.sh --strict   # exit 1 when a prompt was not renewed
#
# Test hooks: WARM_OUT writes the bodies to a directory instead of bob;
# WARM_GROUNDING and WARM_WORKER read files instead of the site and the
# repository; WARM_SKIP_OPENCODE=1 leaves OpenCode out.
set -uo pipefail

LOG_PREFIX="qwen4-warm-render"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOB="${WARM_BOB:-bob.tptpt.in}"
DEST="${WARM_DEST:-/var/lib/qwen4-warm}"
WORKER_REPO="${WARM_WORKER_REPO:-$HOME/git/ludorl82/cloudflare-iac}"
GROUNDING_URL="${WARM_GROUNDING_URL:-https://labodeludo.dev/bob-grounding.json}"
OPENCODE_CONFIG_FILE="${WARM_OPENCODE_CONFIG:-$HOME/.config/opencode/opencode.jsonc}"
PORT="${WARM_PORT:-18181}"
# OpenCode's prompt carries its working directory a fifth of the way in, and
# the cache stops matching there: render it from the directory Ludo's own
# OpenCode window runs in.
OPENCODE_DIR="${WARM_OPENCODE_DIR:-$HOME/tmp}"
DRY=0 STRICT=0
case "${1:-}" in --dry-run) DRY=1 ;; --strict) STRICT=1 ;; esac

log() { printf '%s: %s\n' "$LOG_PREFIX" "$*" >&2; }

tmp="$(mktemp -d)" || exit 0
trap 'rm -rf "$tmp"' EXIT

render_site() {
  local worker="$tmp/worker.mjs" grounding="$tmp/grounding.json"
  if [ -n "${WARM_WORKER:-}" ]; then
    cp "$WARM_WORKER" "$worker" || return 1
  else
    git -C "$WORKER_REPO" fetch -q origin 2>/dev/null || log "fetch of the Worker's repository failed, using what is there"
    git -C "$WORKER_REPO" show origin/HEAD:live/workers/bob-chat/index.js >"$worker" 2>/dev/null || { log "no Worker source"; return 1; }
  fi
  if [ -n "${WARM_GROUNDING:-}" ]; then
    cp "$WARM_GROUNDING" "$grounding" || return 1
  else
    curl -fsS -m 30 -o "$grounding" "$GROUNDING_URL" || { log "no grounding"; return 1; }
  fi
  node "$SCRIPT_DIR/qwen4-warm-render.mjs" site "$worker" "$grounding" >"$tmp/site.json" || { log "site prompt not rendered"; rm -f "$tmp/site.json"; return 1; }
}

render_opencode() {
  [ "${WARM_SKIP_OPENCODE:-0}" = 1 ] && return 0
  command -v opencode >/dev/null || { log "no opencode here"; return 1; }
  [ -r "$OPENCODE_CONFIG_FILE" ] || { log "no OpenCode configuration"; return 1; }
  local cfg="$tmp/opencode.jsonc" body="$tmp/opencode-body.json" proxy
  # The console's own configuration, with qwen4's address swapped for the stand-in.
  sed "s|http://bob.tptpt.in:11434/v1|http://127.0.0.1:$PORT/v1|" "$OPENCODE_CONFIG_FILE" >"$cfg"
  grep -q "127.0.0.1:$PORT" "$cfg" || { log "qwen4's address not found in OpenCode's configuration"; return 1; }
  node "$SCRIPT_DIR/qwen4-warm-capture.mjs" "$body" "$PORT" &
  proxy=$!
  sleep 1
  # stdin closed: `opencode run` waits on it otherwise. Its own data directory,
  # so this run leaves no session in Ludo's list.
  [ -d "$OPENCODE_DIR" ] || { log "no $OPENCODE_DIR"; kill "$proxy" 2>/dev/null; return 1; }
  (cd "$OPENCODE_DIR" && XDG_DATA_HOME="$tmp/opencode-data" OPENCODE_CONFIG="$cfg" timeout 50 opencode run "ok" </dev/null >/dev/null 2>&1)
  kill "$proxy" 2>/dev/null
  wait "$proxy" 2>/dev/null
  [ -s "$body" ] || { log "OpenCode sent no main request"; return 1; }
  node "$SCRIPT_DIR/qwen4-warm-render.mjs" opencode "$body" >"$tmp/opencode.json" || { log "OpenCode prompt not rendered"; rm -f "$tmp/opencode.json"; return 1; }
}

publish() {
  local f="$1" name sum remote
  name="$(basename "$f")"
  [ -s "$f" ] || return 0
  if [ -n "${WARM_OUT:-}" ]; then
    mkdir -p "$WARM_OUT" && cp "$f" "$WARM_OUT/$name" && log "$name written"
    return 0
  fi
  sum="$(sha256sum "$f" | cut -d' ' -f1)"
  remote="$(ssh -n -o ConnectTimeout=8 -o BatchMode=yes "$BOB" "sha256sum '$DEST/$name' 2>/dev/null | cut -d' ' -f1")"
  if [ "$sum" = "$remote" ]; then
    log "$name unchanged"
    [ "$DRY" = 1 ] && return 0
    ssh -n -o ConnectTimeout=8 -o BatchMode=yes "$BOB" "touch '$DEST/$name'" || { log "$name: date not renewed"; return 1; }
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    log "$name would be copied ($(wc -c <"$f") bytes)"
    return 0
  fi
  # Written beside, then renamed: the warm-up never reads half a file.
  if ssh -o ConnectTimeout=8 -o BatchMode=yes "$BOB" "cat >'$DEST/.$name.part' && mv '$DEST/.$name.part' '$DEST/$name'" <"$f"; then
    log "$name copied ($(wc -c <"$f") bytes)"
  else
    log "$name not copied"
    return 1
  fi
}

# The hourly run and the end of the night's chain share a port.
exec 8>"${WARM_LOCK:-$HOME/.cache/qwen4-warm-render.lock}"
flock -w 90 8 || { log "another run has not finished"; exit "$STRICT"; }
rc=0
render_site || rc=1
render_opencode 8>&- || rc=1
publish "$tmp/site.json" || rc=1
publish "$tmp/opencode.json" || rc=1
[ "$STRICT" = 1 ] && exit "$rc"
exit 0
