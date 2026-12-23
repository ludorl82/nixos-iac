#!/usr/bin/env bash
# The visitors' suggestions for labodeludo.dev, as ONE ntfy a morning.
#
# A visitor types `/suggestion <idea>` in the site's terminal; the bob-chat
# Worker (cloudflare-iac) keeps it and hands the list back only to a caller
# holding the token this console already has for the popular questions. Nothing
# on the public side can notify anyone: this script is the only thing that
# does, at most once a day, and only when there is something new.
#
# Called at the end of daily-bob-sync.sh, which runs several times a day; the
# gate below is what makes it a morning digest. It never fails its caller.
#
#   bob-suggestions-digest.sh            # send if it is time and there is news
#   bob-suggestions-digest.sh --dry-run  # print what would be sent, change nothing
#
# Test hooks (scripts/tests/bob-suggestions-digest-test.sh): SUGGESTIONS_JSON
# reads a file instead of the Worker, DIGEST_NOW sets the clock (epoch seconds),
# DIGEST_STATE the state file, DIGEST_SEND a command that receives title and
# body instead of curl.
set -uo pipefail

LOG_PREFIX="bob-suggestions-digest"
URL="${SUGGESTIONS_URL:-https://labodeludo.dev/api/bob/suggestions?days=7}"
TOKEN_FILE="${POPULAR_TOKEN_FILE:-$HOME/.config/bob-popular-token}"
NTFY_URL="${NTFY_URL:-https://ntfy.tptpt.in/alerts}"
NTFY_TOKEN_FILE="${NTFY_TOKEN_FILE:-$HOME/.config/ntfy-diagram-sync-token}"
STATE="${DIGEST_STATE:-$HOME/.local/state/bob-suggestions-digest}"
# Not before this hour, house time: a suggestion typed at 2 a.m. waits.
MORNING_HOUR=7
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

log() { echo "$LOG_PREFIX: $*"; }

now="${DIGEST_NOW:-$(date +%s)}"
today=$(TZ=America/Toronto date -d "@$now" +%F)
hour=$(TZ=America/Toronto date -d "@$now" +%-H)

# State: the day of the last digest, then the timestamp of the newest
# suggestion it carried.
last_day=""; last_seen=""
if [ -s "$STATE" ]; then
  { read -r last_day; read -r last_seen; } < "$STATE" || true
fi

if [ "$DRY" = 0 ]; then
  [ "$hour" -ge "$MORNING_HOUR" ] || { log "before ${MORNING_HOUR} h, nothing sent"; exit 0; }
  [ "$last_day" != "$today" ] || { log "already sent today"; exit 0; }
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/bob-suggestions.XXXXXX")
trap 'rm -rf "$work"' EXIT

if [ -n "${SUGGESTIONS_JSON:-}" ]; then
  cp "$SUGGESTIONS_JSON" "$work/list.json"
else
  [ -s "$TOKEN_FILE" ] || { log "no token ($TOKEN_FILE), skipped"; exit 0; }
  # A Worker from before the endpoint answers 404: that is "nothing yet".
  curl -fsS --max-time 20 -H "Authorization: Bearer $(cat "$TOKEN_FILE")" "$URL" > "$work/list.json" \
    || { log "could not read the suggestions (non-fatal)"; exit 0; }
fi

# New ones only, oldest first: "<newest timestamp>" on the first line, then the
# body. Text is the visitor's own; it is shown, never interpreted.
python3 - "$work/list.json" "$last_seen" > "$work/out.txt" <<'PY' || { log "could not parse the list (non-fatal)"; exit 0; }
import json, sys
src, seen = sys.argv[1], sys.argv[2]
items = json.load(open(src)).get("suggestions", [])
new = sorted(
    (s for s in items if isinstance(s, dict) and isinstance(s.get("text"), str) and str(s.get("t", "")) > seen),
    key=lambda s: str(s.get("t", "")),
)
if new:
    print(f'{new[-1]["t"]}\t{len(new)}')
    body, used = [], 0
    for s in new:
        page = s.get("page")
        line = "- " + " ".join(s["text"].split()) + (f" ({page})" if isinstance(page, str) and page.startswith("/") else "")
        # ntfy cuts a message at 4096 bytes: stay under, and say what was left out.
        if used + len(line.encode()) > 3400:
            body.append(f"… et {len(new) - len(body)} autre(s).")
            break
        body.append(line); used += len(line.encode()) + 1
    print("\n".join(body))
PY

[ -s "$work/out.txt" ] || { log "nothing new"; exit 0; }
IFS=$'\t' read -r newest count < "$work/out.txt"
tail -n +2 "$work/out.txt" > "$work/body.txt"
title="Suggestions des visiteurs du site ($count)"

if [ "$DRY" = 1 ]; then
  echo "$title"; cat "$work/body.txt"; exit 0
fi

if [ -n "${DIGEST_SEND:-}" ]; then
  "$DIGEST_SEND" "$title" "$work/body.txt" || { log "send failed (non-fatal)"; exit 0; }
else
  [ -s "$NTFY_TOKEN_FILE" ] || { log "no ntfy token, nothing sent"; exit 0; }
  curl -fsS --max-time 10 -H "Authorization: Bearer $(cat "$NTFY_TOKEN_FILE")" \
    -H "Title: $title" --data-binary @"$work/body.txt" "$NTFY_URL" >/dev/null 2>&1 \
    || { log "ntfy failed (non-fatal), will retry at the next run"; exit 0; }
fi

# Written only once the digest left: a failed send is retried, never lost.
mkdir -p "$(dirname "$STATE")"
printf '%s\n%s\n' "$today" "$newest" > "$STATE"
log "sent $count suggestion(s)"
