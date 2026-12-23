#!/usr/bin/env bash
# Gives bob the prompts qwen4's warm-up replays (hosts/bob: qwen4-warm).
#
# qwen4 has three slots, one per regular caller, and a caller's first request
# after its prompt has left its slot pays for reading it again (10 to 15 s).
# bob replays each caller's prompt into its slot; this script, on the console,
# is where those prompts come from, because the console is where they can be
# produced exactly:
#
#   0-site.json      the site chat's system prompt, built by the Worker's own
#                    buildSystem() (cloudflare-iac, origin's default branch)
#                    from the grounding production publishes
#   2-opencode.json  OpenCode's main request (system prompt and tools), taken
#                    from a real `opencode run` pointed at a recording stand-in
#
# (1-ha.json, Home Assistant's Bob, is not produced here yet.)
#
# A body is copied to bob only when it changed. Called at the end of
# daily-bob-sync.sh, several times a day: the site's prompt changes with every
# article, OpenCode's with the date it carries. It never fails its caller.
#
#   qwen4-warm-render.sh            # render, copy what changed
#   qwen4-warm-render.sh --dry-run  # render, say what would be copied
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
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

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
  node "$SCRIPT_DIR/qwen4-warm-render.mjs" site "$worker" "$grounding" >"$tmp/0-site.json" || { log "site prompt not rendered"; rm -f "$tmp/0-site.json"; return 1; }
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
  node "$SCRIPT_DIR/qwen4-warm-render.mjs" opencode "$body" >"$tmp/2-opencode.json" || { log "OpenCode prompt not rendered"; rm -f "$tmp/2-opencode.json"; return 1; }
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
  fi
}

render_site
render_opencode
publish "$tmp/0-site.json"
publish "$tmp/2-opencode.json"
exit 0
