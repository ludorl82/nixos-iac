#!/usr/bin/env bash
# night-queue — settles the night's uncertainty queue every day, with qwen4.
#
# Decided by Ludo on 2026-12-08: « il faut qu'elle soit autonome », « avec cronicle,
# push direct ». Since nixos-iac#369 the night (local qwen4, docs-and-drawings.sh)
# only judges: every contradiction it finds goes into labo/nuit/incertitudes.md.
# This job empties it, every morning.
#
# THE MODEL (2026-12-11, Ludo: « remplacer Opus avec qwen4 et la nouvelle consigne »).
# Until 2026-12-11: Claude Opus through `claude -p`. Since then: qwen4 on bob, WITH
# reasoning (llama-server's default; the night turns it off), 192k context (one of the server's two slots), through
# OpenCode. Bench on Opus's 4 runs of December 9–11 (31 entries): with Opus's
# prompt, 1 real error out of 3; with the current prompt ("first try to prove the
# document wrong", lists, dates, rare traps), 3 out of 3, no false fix, 26 decisions
# out of 31 the same as Opus, ~45 min in all.
#
# NO SHELL, NO NETWORK FOR THE MODEL. OpenCode runs in an empty HOME, with its own
# configuration (OPENCODE_CONFIG): only read, grep, glob and edit are allowed,
# everything else is denied ("*: deny"), without ever asking. The model does neither
# git nor network: this script clones, checks that only the allowed files moved,
# commits and pushes straight to labo master.
#
# BOB IS SHARED. llama-server serves two requests at a time (-np 2, since 2026-12-21),
# each slower than alone; the lease still keeps the night's sessions apart: the script waits
# for the night to release its lease on bob (bob-lease.sh), at most NIGHT_QUEUE_WAIT
# min, then takes the lease for the length of the session (the model bench does not
# stop qwen4 under a lease).
#
# THE LAST LETTER OF THE NIGHT (2026-12-15). It used to run at 08:00, long after
# the night. To finish everything by 07:00 it now starts at 05:15 and takes the
# night's turn lock (docs-and-drawings.sh's turn.lock, on this same console)
# BEFORE cloning labo: it runs once A and B+D are done, on the uncertainties A
# has just pushed, and never slips into the seconds between A releasing bob's
# lease and B taking it. flock does not queue in order: if it wins the lock
# before B, B waits for it instead, and the night ends at the same time.
#
# IN BATCHES (2026-12-25). One session for the whole queue filled its context: with
# 24 entries it reached 165k tokens after 30 min, OpenCode compacted the
# conversation, the next answer hit the 32,000-token output cap, and the session
# ended with rc=0 and no report. The script called that « no change » and went green.
# Now each session settles NIGHT_QUEUE_BATCH entries in a fresh context, and each
# batch is committed and pushed as soon as it is done. A batch only counts if its
# report ends with the summary line AND the number of pending entries went down;
# otherwise its edits are dropped and it runs again, half the size; three failures in
# a row stop the run. Three entries, not six: the same morning, six that needed real
# reasoning took 27 min to reach 151k tokens without one edit written. Entries still
# pending at the end (under the NIGHT_QUEUE_MAX cap) = red.
#
# LONG LINES (2026-12-25). OpenCode's read and grep cut every line at 2,000
# characters, and current-state.md has whole paragraphs on one line. Five of that
# morning's entries were about one of them (l. 477): qwen4 guessed the hidden end
# letter by letter with some 150 greps, which is what filled the context. Before each
# batch the script writes readable/, a copy of the labo documents with the lines
# folded and numbered (« L477.2: … »), outside every repo: read only for the model.
#
# Launched by Cronicle (« qwen4 : la file de la nuit ») through a forced-command key
# on the console: run-from-master.sh night-queue.sh (labo-opus-file.sh until
# 2026-12-12).
# Kuma probe (push) in ~/.config/kuma-opus-file-push (keeps the old name on purpose:
# the file lives on the console, outside the repo): green = passed, red = failure,
# nothing = absent.
#
# Settings (environment variables, for trials):
#   NIGHT_QUEUE_MAX       entries handled per run (40)
#   NIGHT_QUEUE_BATCH     entries per session (3)
#   NIGHT_QUEUE_MINUTES   everything ends this many minutes after the launch, waits
#                         included (170: under the 3 h limit of the Cronicle event)
#   NIGHT_QUEUE_BATCH_MINUTES  maximum length of one session (30)
#   NIGHT_QUEUE_STEPS     step cap of a session (400)
#   NIGHT_QUEUE_WAIT      maximum wait for the night's turn, then for bob's lease, in
#                         minutes (60)
#   NIGHT_STATE_DIR       the night's state dir, where turn.lock lives
#   NIGHT_QUEUE_PUSH      0 = do everything but the push (trial); 1 by default
#   NIGHT_QUEUE_URL       qwen4's OpenAI API (http://bob.tptpt.in:11434/v1)
set -uo pipefail
export PATH="$HOME/.local/bin:/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin"
P=night-queue
MAX="${NIGHT_QUEUE_MAX:-40}"
BATCH="${NIGHT_QUEUE_BATCH:-3}"
MINUTES="${NIGHT_QUEUE_MINUTES:-170}"
BATCH_MINUTES="${NIGHT_QUEUE_BATCH_MINUTES:-30}"
end=$(( $(date +%s) + MINUTES * 60 ))
STEPS="${NIGHT_QUEUE_STEPS:-400}"
PUSH="${NIGHT_QUEUE_PUSH:-1}"
WAIT="${NIGHT_QUEUE_WAIT:-60}"
URL="${NIGHT_QUEUE_URL:-http://bob.tptpt.in:11434/v1}"
NIGHT="${NIGHT_DIR_FILE:-$(cd "$(dirname "$0")" && pwd)/night}"
LEASE="${LEASE_BOB_CMD:-$NIGHT/bob-lease.sh}"
# State dir outside the repo: keeps its old name on purpose.
TEMPLATE="${NIGHT_OC_TEMPLATE:-$HOME/.local/state/nightly-diagram-sync/night/opencode-config}"
HOLDER="night-queue:$$"
GH="${GH_BASE:-git@github.com:ludorl82}"
REPOS=(nixos-iac k3s-iac aws-iac cloudflare-iac pfsense-iac ha-iac labodeludo.dev mcp-servers)
ALLOWED=(current-state.md nuit/incertitudes.md nuit/pieges.md)

KUMA_PUSH_URL="${KUMA_PUSH_URL:-$(cat "$HOME/.config/kuma-opus-file-push" 2>/dev/null || true)}"
kuma() { # kuma <up|down> <msg>
  [ -n "$KUMA_PUSH_URL" ] || { echo "$P: no kuma push url — skipping heartbeat"; return 0; }
  curl -fsS --max-time 10 -G "$KUMA_PUSH_URL" \
    --data-urlencode "status=$1" --data-urlencode "msg=${2:0:200}" >/dev/null 2>&1 \
    || echo "$P: kuma push failed (non-fatal)"
}
# fail's message is also the Kuma alert body: the French ones stay French.
fail() { echo "$P: $1"; kuma down "$1"; exit 1; }

DIR="$(cd "$(dirname "$0")" && pwd)"
scratch=$(mktemp -d /tmp/$P.XXXXXX)
# OpenCode's HOME and its config OUTSIDE the working directory: the model does not see them
H=$(mktemp -d /tmp/$P-home.XXXXXX)
lease_taken=0
trap '[ "$lease_taken" = 1 ] && "$LEASE" release "$HOLDER" >/dev/null 2>&1; rm -rf "$scratch" "$H"' EXIT
umask 077
cd "$scratch" || fail "no scratch dir"

# the night's turn first (see THE LAST LETTER above), held until this script exits.
# One deadline for both waits (the turn here, bob's lease below): WAIT in all.
deadline=$(( $(date +%s) + WAIT * 60 ))
TURN_DIR="${NIGHT_STATE_DIR:-$HOME/.local/state/nightly-diagram-sync}"
mkdir -p "$TURN_DIR"
exec {turn}> "$TURN_DIR/turn.lock"
if ! flock -n "$turn"; then
  echo "$P: a letter of the night is running — waiting for its end (at most $WAIT min)"
  flock -w $(( WAIT * 60 )) "$turn" \
    || fail "la nuit occupe encore bob après $WAIT min — rien n'est fait"
  echo "$P: my turn"
fi

git clone -q --depth 50 --branch master "${LABO_REMOTE:-$GH/labo.git}" labo 2>&1 || fail "could not clone labo"
F=labo/nuit/incertitudes.md
[ -f "$F" ] || fail "labo master has no nuit/incertitudes.md"
before=$(grep -c '^## ' "$F" || true)
if [ "$before" -eq 0 ]; then
  echo "$P: the queue is empty — nothing to do"; kuma up "file vide"; exit 0
fi
for d in "${REPOS[@]}"; do
  git clone -q --depth 1 "$GH/$d.git" "$d" 2>&1 || fail "could not clone $d"
done
echo "$P: $before entries in the queue; at most $MAX this morning, $BATCH per session"

# bob: wait until someone else's lease (the night's) is released or expired, then take ours
other_lease() { ssh -n -o BatchMode=yes -o ConnectTimeout=10 "${LEASE_HOST:-bob}" \
  'f=~/.local/state/bail-bob; [ -s $f ] && cat $f' 2>/dev/null \
  | awk -v now="$(date +%s)" '$1 > now { $1=""; sub(/^ /, ""); print; exit }'; }
while holder=$(other_lease) && [ -n "$holder" ]; do
  [ "$(date +%s)" -ge "$deadline" ] && fail "bob est encore pris par « $holder » après $WAIT min — rien n'est fait"
  echo "$P: bob is held by « $holder »; waiting"; sleep 60
done
"$LEASE" wait 30 "$URL" || fail "qwen4 ne répond pas sur $URL"
"$LEASE" take $(( (end - $(date +%s)) / 60 + 10 )) "$HOLDER" && lease_taken=1 || echo "$P: lease not taken (carrying on)"

"$NIGHT/oc-template.sh" seed "$TEMPLATE" "$H" || true
TODAY=$(date +%F)
write_config() { # write_config <entries this session may handle>
  local prompt
  prompt=$(sed -e "s/{max}/$1/g" -e "s/{date}/$TODAY/g" "$DIR/prompts/night-queue.md")
  python3 - "$H/oc.json" "$prompt" "$URL" "$STEPS" <<'PY'
import json, sys
out, prompt, url, steps = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
off = ["bash", "write", "patch", "list", "todowrite", "todoread", "webfetch", "websearch", "codesearch",
       "task", "skill", "question", "lsp", "multiedit", "apply_patch"]
cfg = {"$schema": "https://opencode.ai/config.json", "autoupdate": False, "share": "disabled", "snapshot": False,
  "provider": {"bob": {"npm": "@ai-sdk/openai-compatible", "name": "bob's llama.cpp",
     "options": {"baseURL": url, "apiKey": "local"},
     # reasoning: llama-server's default (no reasoningEffort "none" here)
     "models": {"qwen4": {"name": "qwen4", "temperature": True, "reasoning": True, "tool_call": True,
                          "limit": {"context": 196608, "output": 32768}}}}},
  "model": "bob/qwen4", "tools": {t: False for t in off}, "default_agent": "queue",
  "agent": {"queue": {"mode": "primary", "description": "the night queue", "steps": steps, "prompt": prompt,
            "permission": {"*": "deny", "doom_loop": "deny", "read": "allow", "grep": "allow",
                           "glob": "allow", "edit": "allow"}}}}
json.dump(cfg, open(out, "w"), indent=1)
PY
}

# Entries nobody has looked at today: a settled entry is gone, one that stays
# carries a « - file (... <today>) : » line (see the prompt).
pending() {
  awk -v today="$TODAY" '
    /^## / { n += open; open = 1; next }
    /^ *- (file|Opus) \(/ && index($0, today) { open = 0 }
    END { print n + open }' "$F"
}
left() { grep -c '^## ' "$F" || true; }

write_readable() { # readable/<name>.md: labo's documents, long lines folded
  python3 - labo readable <<'PY'
import pathlib, sys, textwrap
src, dst = map(pathlib.Path, sys.argv[1:3])
dst.mkdir(exist_ok=True)
for name in ("current-state.md", "history.md", "backlog.md", "nuit/pieges.md"):
    f = src / name
    if not f.is_file(): continue
    out = []
    for n, line in enumerate(f.read_text().split("\n"), 1):
        parts = textwrap.wrap(line, 900, break_long_words=False, break_on_hyphens=False,
                              replace_whitespace=False, drop_whitespace=False) or [""]
        out += [f"L{n}: {parts[0]}"] if len(parts) == 1 else [f"L{n}.{i}: {p}" for i, p in enumerate(parts, 1)]
    (dst / f.name).write_text("\n".join(out) + "\n")
PY
}

# run_batch <entries> <minutes>: one session. 0 = done and pushed (or committed,
# without push); 1 = nothing usable, labo put back as it was, the reason in $why.
why=""
run_batch() {
  local out="$H/session.jsonl" rc report steps_run changes c ok p d summary was now
  was=$(pending)
  write_config "$1" || fail "configuration OpenCode impossible"
  write_readable || fail "copie lisible des documents impossible"
  ( cd "$scratch" && HOME="$H" XDG_CONFIG_HOME="$H/.config" XDG_DATA_HOME="$H/.local/share" \
      XDG_STATE_HOME="$H/.local/state" OPENCODE_CONFIG="$H/oc.json" OPENCODE_DISABLE_AUTOUPDATE=1 \
      "$NIGHT/memory-guard.sh" 6144 timeout "${2}m" opencode run --format json --agent queue \
      "Settle the queue now, then end with the report." < /dev/null > "$out" 2> "$H/session.err" )
  rc=$?
  report=$(python3 -c 'import json,sys
txt=[]
for l in open(sys.argv[1]):
    try: e=json.loads(l)
    except Exception: continue
    p=e.get("part") or {}
    if p.get("type")=="text" and p.get("text"): txt.append(p["text"])
print(txt[-1].strip() if txt else "")' "$out")
  steps_run=$(python3 -c 'import json,sys
n=0
for l in open(sys.argv[1]):
    try: n+=json.loads(l).get("type")=="step_start"
    except Exception: pass
print(n)' "$out")
  echo "$P: session over (rc=$rc, $steps_run steps)"
  echo "$report"

  # GATE: only the allowed files moved, in labo only
  changes=$(git -C labo status --porcelain -uall | sed 's/^...//')
  for c in $changes; do
    ok=0; for p in "${ALLOWED[@]}"; do [ "$c" = "$p" ] && ok=1; done
    [ "$ok" = 1 ] || fail "fichier hors permis modifié : $c — lot pas poussé"
  done
  for d in "${REPOS[@]}"; do
    [ -z "$(git -C "$d" status --porcelain)" ] || fail "la session a modifié $d — lot pas poussé"
  done

  # The prompt's last report line: "summary: N handled, C fixes, Q qwen4 errors, L left"
  summary=$(grep -E '^summary' <<<"$report" | tail -1)
  now=$(pending)
  why=""
  if [ "$rc" -eq 124 ]; then why="la session a dépassé ${2} min"
  elif [ "$rc" -ne 0 ]; then why="la session a échoué (rc=$rc) : $(tail -c 200 "$H/session.err" | tr '\n' ' ')"
  elif [ -z "$summary" ]; then why="la session a fini sans bilan"
  elif [ "$now" -ge "$was" ]; then why="la session n'a réglé aucune entrée"
  fi
  if [ -n "$why" ]; then
    git -C labo reset -q --hard HEAD || fail "could not reset labo"
    return 1
  fi

  # shellcheck disable=SC2086  # a list of paths without spaces (the gate above)
  git -C labo add -- $changes
  git -C labo -c user.name="labo (qwen4, night queue)" -c user.email="labo@labo.invalid" \
    commit -q -F - <<MSG || fail "commit failed"
night: queue batch settled by qwen4 ($was → $now to do)

$report
MSG
  git -C labo show --stat --format= HEAD
  if [ "$PUSH" != 1 ]; then
    echo "$P: NIGHT_QUEUE_PUSH=$PUSH — commit kept, not pushed"; return 0
  fi
  git -C labo push -q origin HEAD:master 2>&1 \
    || { git -C labo -c user.name="labo (qwen4, night queue)" -c user.email="labo@labo.invalid" \
           pull -q --rebase origin master && git -C labo push -q origin HEAD:master; } \
    || fail "push to labo master failed — batch not recorded"
  echo "$P: pushed $(git -C labo rev-parse --short HEAD); to do: $was → $now; $summary"
}

todo=$(pending)
floor=$(( todo > MAX ? todo - MAX : 0 ))   # what the cap leaves for tomorrow
size=$BATCH; failures=0; row=0; stopped=""
while todo=$(pending) && [ "$todo" -gt "$floor" ]; do
  minutes=$(( (end - $(date +%s)) / 60 ))
  [ "$minutes" -ge 5 ] || { stopped="plus de temps"; break; }
  [ "$minutes" -le "$BATCH_MINUTES" ] || minutes=$BATCH_MINUTES
  n=$(( todo - floor < size ? todo - floor : size ))
  echo "$P: batch of $n, $todo to do, at most $minutes min"
  if run_batch "$n" "$minutes"; then
    row=0
  else
    failures=$(( failures + 1 )); row=$(( row + 1 ))
    echo "$P: batch dropped: $why"
    [ "$row" -lt 3 ] || { stopped="3 lots ratés de suite, le dernier : $why"; break; }
    size=$(( n > 1 ? n / 2 : 1 ))
  fi
done

[ -z "$stopped" ] || fail "file : $before → $(left), $todo pas regardées ($stopped)"
echo "$P: done; queue: $before → $(left)"
kuma up "file : $before → $(left) ; lots ratés puis repris : $failures"
