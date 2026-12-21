#!/usr/bin/env bash
# Diagram sync — headless Claude Code sessions with a hard boundary between
# the private and public halves, driven deterministically from the console
# container (Cronicle dials this via a forced-command SSH key).
#
# SCHEDULE: DAILY, 02:50 America/Toronto (04:45 from 2026-09-13 to 2026-12-15,
# moved so the night, the 05:15 queue included, ends by 07:00) — after the 02:35
# Cronicle chain (drift checks -> nixos-iac drift -> Architecture Refresh) has
# refreshed the data. It was weekly (Sunday) from 2026-09-07 to 2026-09-13,
# because redrawing on Opus every night did not fit the subscription; the
# move to a hosted Qwen model (see "Models" below) is what made a daily run
# affordable, and the "no input changed" skip below keeps quiet days free.
# Cronicle's own schedule is the authority; comments rot, and this one did
# twice ("daily ~08:00" until 2026-09-07, "weekly" until 2026-09-13).
#
#   Session A (PRIVATE): reconciles labo/current-state.md against the four
#     private IaC repos. (Session C reconciled physical-layout.md until
#     2026-12-12, when that file became current-state.md's « Physical layout »
#     section; C is retired and its letter does nothing.) They run only when the iac-drift status page says the repos
#     matched reality this morning (doc->repos sync is then safe by
#     transitivity). The driver commits DIRECTLY to labo master, but
#     only that one file, added by name, never a sweep (shared checkout).
#
#   The fleet seed (PRIVATE): its own session again, writing a sanitized
#     hardware list OUTSIDE any repo. It was once a second deliverable of
#     session A and starved it of turns, losing both jobs — hence the rule
#     that every session here has exactly one deliverable.
#
#   Sessions B and D (PUBLIC): redraw the architecture from the topology
#     and the rack elevations from the fleet seed — one deliverable each,
#     sharing one clone and one build. Runs in a scratch dir that
#     contains ONLY public material — a session that read the private repos
#     never writes public content, and vice versa. Its one allowed file is
#     mechanically gated by scan-public.py before commit.
#
# Models. Since 2026-09-13 every session runs on a hosted Qwen model on
# Alibaba Cloud Model Studio, driven by Qwen Code (DIAGRAM_AUTHOR=qwen, the
# default): qwen3.8-flash for every session — the QWEN_MODEL_* variables
# below say why. DIAGRAM_AUTHOR=claude brings back the
# Claude Code sessions that ran here before, pinned per session (A, C, B on
# Opus 5; D on Sonnet 5), and the test harness uses it because a stub
# `claude` is what it knows how to fake.
#
# Why that model, and why an agent rather than the fixed harness that was
# tried first: the planted-lies bench of 2026-09-13 (five false sentences in
# the architecture drawing, three draws each). In the real session B, Opus 5
# corrected 15/15 and Sonnet 5 0/15; through Qwen Code, qwen3.8-max corrected
# 5/5 and the 3.5 generation nothing at all; and the same models did WORSE in
# a fixed judge-only harness than as agents. The lab's own 35B model was
# excluded by the same bench (0 everywhere, quantised or not). Written up on
# labodeludo.dev under « Cinq mensonges plantés dans un dessin ».
#
# What the switch buys is a daily cadence: ~5 $US for a heavy Sunday, well
# under a dollar for a quiet day, against Opus's equivalent that only fit
# because a subscription absorbed it. What it costs is that sessions A and C
# now send the private repos to a hosted model in Singapore — decided by the
# user on 2026-09-13, stated in the site's privacy policy, not to be
# rediscovered here as a leak.
#
# Cheap skip: when neither the private repos nor the public snapshots moved
# since the last run, no Claude session is started at all.
#
# Honesty: Kuma push at the end (so a silent night still beats a dead job —
# the monitor fires on ABSENCE), ntfy summary when something changed or
# failed. Any unexpected failure exits non-zero so Cronicle shows red.
set -euo pipefail

# EACH LETTER ON ITS OWN (2026-12-12). A, B, C and D used to be one chain: one
# Cronicle event, one lock, one "did anything move", B and D in one session.
# Relaunching B meant the whole night, and a failing A was retried every time
# you only wanted the drawing. Now `--letters` (or NIGHT_LETTERS) names the
# letters this run does — `--letters B`, `--letters A,C`; all four by default —
# and Cronicle has one event per letter. What stays shared is what must be:
#   - bob: a model session at a time (llama-server has ONE slot), so runs of
#     different letters queue on turn.lock instead of sharing the slot, and
#     the same letter twice is refused at once (run-<L>.lock);
#   - the night's state file (nights/<night>.json), written under turn.lock;
#   - the site's `dev` branch, which B and D push to with push_rebase.
# Everything else is per selection: what moved since IT last ran
# (last-heads-<letters>), its in-flight marker, its Kuma monitors, its log
# directory. The full night (ABCD) keeps the historical names.
letters_arg="${NIGHT_LETTERS:-A,B,C,D}"
while [ $# -gt 0 ]; do
  case "$1" in
    # --lettres: its name until 2026-12-12, still accepted (an old forced-command
    # key on coquille can fire before comin has deployed the new ones)
    --letters|--lettres) letters_arg="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
    --letters=*|--lettres=*) letters_arg="${1#*=}"; shift ;;
    *) echo "docs-and-drawings: unknown argument '$1' (only --letters A,B,C,D)" >&2; exit 2 ;;
  esac
done
LETTERS=""
for _l in A B C D; do
  # "A,C", "a c" and "AC" all mean A and C (the detached copy is handed "AC")
  if [[ "${letters_arg^^}" == *"$_l"* ]]; then LETTERS+="$_l"; fi
done
if [ -z "$LETTERS" ] || [ -n "$(tr -d 'ABCDabcd, ' <<<"$letters_arg")" ]; then
  echo "docs-and-drawings: --letters takes A, B, C and/or D (got '$letters_arg')" >&2
  exit 2
fi
LETTER_LIST=$(sed 's/./& /g; s/ $//' <<<"$LETTERS")   # "A C"
wants() { [[ "$LETTERS" == *"$1"* ]]; }
# how a whole-run message names this run: "A–D — chaîne de nuit", or "B", "A, C"
if [ "$LETTERS" = ABCD ]; then LETTERS_TITLE="A–D — chaîne de nuit"
else LETTERS_TITLE=$(sed 's/ /, /g' <<<"$LETTER_LIST"); fi
if [ "$LETTERS" = ABCD ]; then SUFFIX=""; else SUFFIX="-$LETTERS"; fi
set -- --letters "$LETTERS"   # what the detached copy is handed

# Bash reads a script INCREMENTALLY, by byte offset. Overwriting this file
# while a run is in flight — deploying a new copy to ~/scripts, say — makes
# the running job resume at that offset inside the NEW content, which shows
# up as absurd errors far from the real cause (2026-08-08: "fleet_published:
# unbound variable" on a line where it plainly was bound). Re-exec from an
# immutable snapshot so a mid-run deploy is harmless.
if [ "${DIAGRAM_SYNC_SNAPSHOT:-}" != "1" ]; then
  snap=$(mktemp /tmp/docs-and-drawings.XXXXXX.sh)
  # the snapshot runs from /tmp: keep where the real script (and scripts/night/) lives
  DIAGRAM_SYNC_HOME="$(cd "$(dirname "$0")" && pwd)"; export DIAGRAM_SYNC_HOME
  cat "$0" > "$snap"
  chmod +x "$snap"

  # DETACHED FROM THE CALLER (2026-09-16). This job used to live INSIDE the
  # ssh session Cronicle holds open for its whole hour. At 16:15 that day the
  # cronicle Deployment was updated, the old pod went away, the ssh died with
  # it, and SIGHUP took the driver down between sessions C and B. Nothing
  # reported it — not Cronicle, whose record of the job lived in the pod, and
  # not this script's own on_exit, whose Kuma push died in the same signal.
  # Kuma 57 has no heartbeat for that run at all.
  #
  # So the run itself goes into its own session with its own log file, and
  # this process only FOLLOWS it: it replays the log to stdout (Cronicle's job
  # log reads as before) and exits with the run's own code. If whoever is
  # following goes away, only the follower dies; the run finishes, pushes its
  # own heartbeat, and leaves its code in a file.
  #
  # DIAGRAM_SYNC_ATTACHED=1 keeps the old in-process behaviour, for debugging
  # a run by hand with the output straight on the terminal.
  #
  # JOB_RUNNER=1 means scripts/job-runner.sh already detached this run and is
  # logging it — detaching twice would only split one run into two log files.
  if [ "${DIAGRAM_SYNC_ATTACHED:-}" = 1 ] || [ "${JOB_RUNNER:-}" = 1 ]; then
    DIAGRAM_SYNC_SNAPSHOT=1 exec "$snap" "$@"
  fi
  # The same directory job-runner.sh writes, so modules/console-log-shipping.nix
  # ships a run to Loki whichever way it was started.
  # (job-runner.sh's name for the same run: `--letters A` is
  # docs-and-drawings-letters-A, no argument is docs-and-drawings)
  runs="${JOB_RUNNER_LOGS:-$HOME/.local/state/jobs}/docs-and-drawings${SUFFIX:+-letters$SUFFIX}"
  mkdir -p "$runs"
  run="$runs/$(date -u +%Y%m%dT%H%M%SZ)-$$"
  # Thirty runs of history is a month of nights and costs nothing.
  # `|| true`: on the very first run there is no log yet, `ls` exits 2, and
  # under `set -e -o pipefail` that killed the driver silently before it had
  # started anything — caught by the end-to-end suite, not by reading.
  { ls -1t "$runs"/*.log 2>/dev/null | tail -n +31 | sed 's/\.log$//' \
      | while read -r old; do rm -f "$old".log "$old".rc "$old".pid; done; } || true
  # --norc --noprofile, and the ssh variables removed (2026-09-16). Debian's
  # bash reads ~/.bashrc for a NON-interactive `bash -c` when SSH_CLIENT is set
  # and SHLVL is low — exactly the situation under a Cronicle forced command.
  # The console's ~/.bashrc does `exec zsh` before its interactive guard, so the
  # detached child became a zsh reading /dev/null and exited 0 having run
  # nothing: "never started", every job, from the moment this shipped. The
  # tests had run in an interactive shell with a high SHLVL and could not see
  # it. Stripping SSH_* also protects every `bash -c` the job itself spawns —
  # the model sessions run their shell tools that way.
  RUN_RC="$run.rc" DIAGRAM_SYNC_SNAPSHOT=1 \
    env -u SSH_CLIENT -u SSH2_CLIENT -u SSH_CONNECTION \
    setsid bash --norc --noprofile -c 'echo $$ > "$1"; shift; "$@"; echo $? > "$RUN_RC"' \
      _ "$run.pid" "$snap" "$@" < /dev/null > "$run.log" 2>&1 &
  for _ in $(seq 1 50); do [ -s "$run.pid" ] && break; sleep 0.1; done
  if [ ! -s "$run.pid" ]; then
    echo "docs-and-drawings: the detached run never started (see $run.log)"
    exit 70
  fi
  tail -n +1 -F --pid="$(cat "$run.pid")" "$run.log" 2>/dev/null
  # tail can return a beat before the last lines are flushed to the file it
  # follows; the rc file is written after them, so its presence means done.
  for _ in $(seq 1 50); do [ -s "$run.rc" ] && break; sleep 0.1; done
  if [ -s "$run.rc" ]; then
    exit "$(cat "$run.rc")"
  fi
  echo "docs-and-drawings: the run ended without recording an exit code — killed? see $run.log"
  exit 70
fi
trap 'rm -f "$0"' EXIT   # the snapshot deletes itself

export PATH="$HOME/.local/bin:/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin"

GIT_BASE="$HOME/git/ludorl82"
PRIVATE_REPOS=(nixos-iac k3s-iac aws-iac cloudflare-iac)
# k3s-iac is public since 2026-12-20; what Argo CD deploys from, and the ten
# applications that stayed private, are in k3s-iac-private. Counted in "what
# moved" wherever its clone exists (the console has it, the test worlds do not).
[ -d "$GIT_BASE/k3s-iac-private/.git" ] && PRIVATE_REPOS+=(k3s-iac-private)
# nixos-iac followed on 2026-12-21.
[ -d "$GIT_BASE/nixos-iac-private/.git" ] && PRIVATE_REPOS+=(nixos-iac-private)
# aws-iac and cloudflare-iac the same day.
[ -d "$GIT_BASE/aws-iac-private/.git" ] && PRIVATE_REPOS+=(aws-iac-private)
[ -d "$GIT_BASE/cloudflare-iac-private/.git" ] && PRIVATE_REPOS+=(cloudflare-iac-private)
PUBLIC_REPOS=(nixos-iac-public k3s-iac-public aws-iac-public cloudflare-iac-public)
# The state and cache keep the script's old name (nightly-diagram-sync.sh until
# 2026-12-12): moving them would risk B's record and the night's resume for
# nothing.
STATE_DIR="$HOME/.local/state/nightly-diagram-sync"
# SHADOW (NIGHT_SHADOW=1): the local sessions A and C only, beside the real night,
# for the two weeks of comparison the plan asks before the switch. Its own
# state (seen-*, rotation cursor, lock), its own Kuma push, and it never
# touches master: each session force-pushes its commit to `night-shadow-<A|C>`,
# cut from master, so the branch IS the diff the local night would have made.
NIGHT_SHADOW="${NIGHT_SHADOW:-0}"
[ "$NIGHT_SHADOW" = 1 ] && STATE_DIR="$STATE_DIR-shadow"
FLEET_OUT="$HOME/.cache/nightly-diagram-sync/fleet.json"
# THE PUBLISHED SEED IS READ AT ORIGIN, NEVER IN THE SHARED CHECKOUT
# (2026-12-10). It used to be "$GIT_BASE/labodeludo.dev/src/data/fleet.json":
# a checkout nobody pulls, parked on `main` since 10-16 with 41 devices while
# dev carried 42. The device compare below therefore said "differs" every
# single night, and every night session B ran for nothing — seven minutes of
# bob to conclude "already matched", and once (12-09) a kill by the memory
# guard. Same rule as the private docs: the driver reads what is pushed.
# fetch_published_seed fills this copy from origin/dev before it is read; an
# unreachable site leaves it absent, which both readers take as "changed".
SITE_REMOTE="git@github.com:ludorl82/labodeludo.dev.git"
SEED_PUBLISHED="$STATE_DIR/fleet.published.json"
# B's own safety net: when nothing it draws from has moved, its session is
# skipped — but never for longer than this, and never across a prompt change
B_MAX_SKIP_DAYS="${B_MAX_SKIP_DAYS:-7}"
STATE="$STATE_DIR/last-heads$SUFFIX"
# where a redraw goes when it cannot reach the remote — outside every repo
# and outside the scratch dir, which is exactly what makes it survive
RESCUE_DIR="$STATE_DIR/rescue"
# the exact request the content filter refused, kept seven days — see
# keep_refused_requests
REFUSED_DIR="$STATE_DIR/refused"
# overridable for the same reason KUMA_PUSH_URL is: so the test harness can
# point the drift gate at a fixture instead of the live status page
KUMA_STATUS="${KUMA_STATUS:-https://kuma.tptpt.in/api/status-page/heartbeat/iac-drift}"
# push monitor #57, letter A (« A — Réconciliation du réseau », once
# « nightly-diagram-sync »; B, C, D have their own since 2026-12-12, see
# kuma_url_for) — URL kept out of the repo,
# same imperative-console-state convention as the ntfy token below
KUMA_PUSH_FILE="$HOME/.config/kuma-diagram-sync-push"
[ "$NIGHT_SHADOW" = 1 ] && KUMA_PUSH_FILE="$HOME/.config/kuma-diagram-sync-shadow-push"
KUMA_PUSH_URL="${KUMA_PUSH_URL:-$(cat "$KUMA_PUSH_FILE" 2>/dev/null || true)}"
NTFY_URL="https://ntfy.tptpt.in/alerts"
# write-only token for ntfy user diagram-sync — imperative console state
# (like the container's authorized_keys), never committed to any repo
NTFY_TOKEN=$(cat "$HOME/.config/ntfy-diagram-sync-token" 2>/dev/null || true)
LOG_PREFIX="docs-and-drawings"
[ -n "$SUFFIX" ] && LOG_PREFIX="docs-and-drawings[$LETTERS]"
[ "$NIGHT_SHADOW" = 1 ] && LOG_PREFIX="docs-and-drawings[shadow]"

# Who writes the deliverables: `qwen` (Qwen Code, hosted model — see the
# header) or `claude` (the Claude Code sessions of before). Qwen Code keeps
# its settings, transcripts and usage ledger under $HOME/.qwen; the pipeline
# gets its own HOME so it never touches the console user's interactive setup.
AUTHOR="${DIAGRAM_AUTHOR:-qwen}"
# One model, qwen3.8-flash, measured twice on 2026-09-13 with planted lies in
# Qwen Code: B (public drawing) 15/15 corrected over three draws, the same
# score as Opus 5 and qwen3.8-max, at 0.06 USD a run; A (private doc,
# current-state.md vs the four repos) 5/5 corrected on one draw, zero false
# alarms on the intact doc, and the real GPU/embeddings drift of that evening
# fixed in all six runs, at ~0.15 USD a run. Two variables so a session can be
# moved back to max from the env if its reconciliations ever disappoint.
QWEN_MODEL_PUBLIC="${QWEN_MODEL_PUBLIC:-qwen3.8-flash}"
QWEN_MODEL_PRIVATE="${QWEN_MODEL_PRIVATE:-qwen3.8-flash}"
QWEN_BASE="${QWEN_BASE:-https://dashscope-intl.aliyuncs.com/compatible-mode/v1}"
QWEN_HOME="$HOME/.config/qwen-pipeline"
# Who draws B and D. `local` (THE DEFAULT since 2026-12-07, Ludo: « fais passer
# b et d sur le modèle local aussi », « on peut utiliser opencode plutôt que qwen
# code ») = OpenCode on qwen4 at bob's Ollama, its own built-in tools (read,
# edit, grep, glob) and only the shell commands the task names: nothing leaves
# the house at night any more. The bench of 2026-12-05 had qwen4 level with the
# hosted flash on B (11/15 vs 12/15, through Qwen Code; intact drawings
# untouched). `hosted` brings back Qwen Code on Model Studio for B and D.
AUTHOR_PUBLIC="${DIAGRAM_AUTHOR_PUBLIC:-local}"
LOCAL_BASE="${LOCAL_BASE:-http://bob.tptpt.in:11434/v1}"
LOCAL_MODEL="${LOCAL_MODEL:-qwen4}"
# Wall clock of a local B or D session, in minutes. The Cronicle event is killed
# at 3 h (10 800 s since 2026-12-11; 7 200 before); A takes up to 90 min of pass
# 1 and C 25, so B and D get 20 each. Measured: one real B on bob, 5.5 to 7.5 min.
LOCAL_WALL_MIN="${LOCAL_WALL_MIN:-20}"
# B/D's system prompt, from the master copy run-from-master keeps (the shared
# checkout under $GIT_BASE can be weeks behind, and would not have it)
PROMPTS_DIR="${PROMPTS_DIR:-${RUN_FROM_MASTER_REPO:-$HOME/.cache/nixos-iac}/scripts/prompts}"
# USD per 1M tokens — input, cached input, output — for the summary line only.
# The cached rate is MEASURED, not read: Model Studio's page says 20 % of input
# for most models but "see the console" for qwen3.8-max, and the first billed
# run (2026-09-13, 11.6M tokens, 96 % cached) came to 3.20 USD where 20 %
# would have been 5.96 — that is ~7.5 % of input. Re-check against the bill
# after a month; the summary is only as honest as this line.
QWEN_PRICE_IN=2; QWEN_PRICE_CACHED=0.15; QWEN_PRICE_OUT=6
# flash: 0.15 / 0.47 list; cache assumed at the same ~7.5 % share of input
QWEN_FLASH_PRICE_IN=0.15; QWEN_FLASH_PRICE_CACHED=0.011; QWEN_FLASH_PRICE_OUT=0.47
# The key is read from KeePass at run time (same hop the other consoles use)
# and lives only in this process's environment — never in a file, never on a
# command line. QWEN_API_KEY in the environment (the test harness) wins.
QWEN_API_KEY="${QWEN_API_KEY:-}"
# Who reconciles the PRIVATE documents (sessions A and C). `night` = qwen4 on bob,
# LOCAL, through the guided OpenCode harness in scripts/night/ (README there):
# nothing private leaves the house, the night writes only the simple facts it
# can prove, and everything else goes to labo/nuit/incertitudes.md for Opus's
# weekly pass. THE DEFAULT since 2026-12-07 (Ludo: « je veux qu'on bascule
# tout de suite », no shadow fortnight): Cronicle reaches this script through a
# forced-command key, which passes no environment, so the default IS the switch.
# DIAGRAM_AUTHOR_PRIVATE=qwen brings back the hosted sessions for A and C.
# B and D (public data only) stay on the hosted model until their own harness.
AUTHOR_PRIVATE="${DIAGRAM_AUTHOR_PRIVATE:-night}"
[ "$NIGHT_SHADOW" = 1 ] && AUTHOR_PRIVATE=night
# The harness is read from the master copy run-from-master keeps — the snapshot
# this script re-execs from lives in /tmp, beside nothing.
NIGHT_DIR="${NIGHT_DIR:-${RUN_FROM_MASTER_REPO:-$HOME/.cache/nixos-iac}/scripts/night}"
NIGHT_UNCERTAIN_FILE="nuit/incertitudes.md"   # in the labo doc repo, French
# Kills one OpenCode session whose memory runs past NIGHT_MEM_MAX_MIB, before the
# kernel picks a victim in the 14 GiB console (2026-12-08: lots at 12 GiB took a
# session of Ludo's with them). Beside this script, not in NIGHT_DIR, so the
# tests' stub harness still runs B/D under the real guard.
MEMORY_GUARD="${MEMORY_GUARD:-${DIAGRAM_SYNC_HOME:-$(cd "$(dirname "$0")" && pwd)}/night/memory-guard.sh}"
OC_TEMPLATE_CMD="${OC_TEMPLATE_CMD:-${DIAGRAM_SYNC_HOME:-$(cd "$(dirname "$0")" && pwd)}/night/oc-template.sh}"
OC_TEMPLATE_DIR="${NIGHT_OC_TEMPLATE:-$STATE_DIR/night/opencode-config}"

mkdir -p "$STATE_DIR" "$(dirname "$FLEET_OUT")"
# ONE-TIME MOVE (2026-12-12): the local harness's state lived in $STATE_DIR/nuit
# with French file names; scripts/night/ now writes $STATE_DIR/night. Keep the
# rotation cursors and the neighbour records; the proof memory had French keys
# and is left behind (one night of re-judging rebuilds it). The template is reseeded.
if [ -d "$STATE_DIR/nuit" ] && [ ! -e "$STATE_DIR/night" ]; then
  mkdir -p "$STATE_DIR/night"
  for _f in "$STATE_DIR"/nuit/curseur-*; do
    [ -e "$_f" ] && mv "$_f" "$STATE_DIR/night/cursor-${_f##*/curseur-}"
  done
  for _f in "$STATE_DIR"/nuit/voisines-vues-*; do
    [ -e "$_f" ] && mv "$_f" "$STATE_DIR/night/neighbours-seen-${_f##*/voisines-vues-}"
  done
  # the rest (run traces, old proofs) stays readable beside, untouched
  mv "$STATE_DIR/nuit" "$STATE_DIR/nuit-before-2026-12-12"
fi

# ONE RUN AT A TIME. Detached from its caller, a run can now outlive the ssh
# that started it — so Cronicle can start the next one while it is still
# going, and two runs would commit into the same repositories at once. The
# lock is taken before anything else, and in particular before on_exit is
# installed: a run that did not get the lock must never touch the in-flight
# marker, which belongs to the run that did.
#
# Per letter since 2026-12-12: a run holds run-<L>.lock for each of its
# letters, so the same letter twice is refused (exit 0, as before), while
# another letter is let through to wait its turn on bob below.
in_flight_note() { # the in-flight markers, on one line
  local m; m=$(cat "$STATE_DIR"/in-flight* 2>/dev/null | paste -sd' ' -) || true
  echo "${m:-no marker}"
}
for _l in $LETTER_LIST; do
  exec {_fd}> "$STATE_DIR/run-$_l.lock"
  if ! flock -n "$_fd"; then
    echo "$LOG_PREFIX: another run is still in flight for $_l ($(in_flight_note)) — not starting a second one"
    exit 0
  fi
done
# ONE LETTER AT A TIME ON BOB. Two letters launched together (four events at
# 04:45, or a relaunch by hand during the night) queue here rather than split
# llama-server's single slot — which would only make both slower and push
# them into their wall-clock limits. The wait is bounded; giving up is a
# failure Cronicle shows and Kuma hears as an absence.
exec {_turn}> "$STATE_DIR/turn.lock"
if ! flock -n "$_turn"; then
  echo "$LOG_PREFIX: another letter is running ($(in_flight_note)) — waiting for its end (at most ${NIGHT_TURN_WAIT_MIN:-300} min)"
  if ! flock -w $(( ${NIGHT_TURN_WAIT_MIN:-300} * 60 )) "$_turn"; then
    echo "$LOG_PREFIX: still not my turn after ${NIGHT_TURN_WAIT_MIN:-300} min — giving up"
    exit 1
  fi
  echo "$LOG_PREFIX: my turn"
fi

# A RUN THAT DIED WITHOUT SAYING SO. The marker is written here and removed
# only by an exit that either succeeded or reported its own failure. A run
# that is SIGKILLed, or whose host goes down, cannot remove it — so the NEXT
# run finds it and says so at once, instead of leaving the gap to a monitor
# that notices silence hours later. It is the one signal that survives a
# kill -9, precisely because a different process emits it.
INFLIGHT="$STATE_DIR/in-flight$SUFFIX"
if [ -s "$INFLIGHT" ]; then
  orphan="the previous run ($(cat "$INFLIGHT")) never recorded a clean end — killed, host down, or a failure its own report may not have delivered; check $STATE_DIR/runs"
  echo "$LOG_PREFIX: $orphan"
  # every letter's monitor (kuma_url_for is defined further down, so inline)
  for L in $LETTER_LIST; do
    u="KUMA_PUSH_URL_$L"; u="${!u:-}"
    f="$HOME/.config/kuma-nuit-$(tr 'A-Z' 'a-z' <<<"$L")-push"
    if [ -z "$u" ] && [ "$L" != A ] && [ "$NIGHT_SHADOW" != 1 ] && [ -s "$f" ]; then u=$(cat "$f"); fi
    # falls back to #57: pushed once, with A or with the first letter
    if [ -z "$u" ] && [ "$L" != A ] && [ "$L" != "${LETTERS:0:1}" ]; then continue; fi
    curl -fsS --max-time 10 -G "${u:-${KUMA_PUSH_URL:-http://127.0.0.1:9/}}" \
      --data-urlencode "status=down" --data-urlencode "msg=$orphan" >/dev/null 2>&1 || true
  done
  [ -n "$NTFY_TOKEN" ] && curl -fsS --max-time 10 -H "Authorization: Bearer $NTFY_TOKEN" \
    -H "Title: $LETTERS_TITLE — un passage a disparu" -d "$orphan" "$NTFY_URL" >/dev/null 2>&1 || true
fi
printf 'started %s, pid %s, letters %s\n' "$(date -u +%FT%TZ)" "$$" "$LETTERS" > "$INFLIGHT"

summary=()
fail=0

# ONE STATE FILE PER NIGHT, AND A RERUN THAT RESUMES (2026-12-09).
#
# nights/<night>.json says, step by step, what this night did: running, done,
# skipped or failed, with the summary lines that step wrote as its reason. A
# step left « running » is one the run died in (the in-flight marker above says
# a run vanished; this says WHERE). A rerun of the same night skips the steps
# already « done » — A and C take hours of bob — and redoes everything else.
# (Until 2026-12-12 it was etat/<night>.json, with French keys.)
# The night is the UTC date the run started on; NIGHT_ID overrides it (the
# tests run several nights in one day) and NIGHT_RESUME=0 redoes everything.
NIGHT_STATE_DIR="$STATE_DIR/nights"
NIGHT_ID="${NIGHT_ID:-$(date -u +%F)}"
NIGHT_STATE="$NIGHT_STATE_DIR/$NIGHT_ID.json"
mkdir -p "$NIGHT_STATE_DIR"
rm -rf "$STATE_DIR/etat" 2>/dev/null || true   # French-keyed files, before 2026-12-12
find "$NIGHT_STATE_DIR" -name '*.json' -mtime +30 -delete 2>/dev/null || true
state_set() { # state_set <step> <status> [reason]
  python3 - "$NIGHT_STATE" "$1" "$2" "${3:-}" <<'PYSTATE' || echo "$LOG_PREFIX: WARNING: could not write $NIGHT_STATE"
import json, os, sys, time
path, step, status, reason = sys.argv[1:5]
try:
    e = json.load(open(path))
except Exception:
    e = {"night": os.path.basename(path)[:-5], "steps": {}}
now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
d = e["steps"].setdefault(step, {})
if status == "running":
    d["start"] = now; d.pop("end", None)
else:
    d["end"] = now
d["status"] = status
d["reason"] = reason
d["tries"] = d.get("tries", 0) + (status == "running")
e["updated"] = now
tmp = path + ".tmp"
json.dump(e, open(tmp, "w"), ensure_ascii=False, indent=1)
os.replace(tmp, path)
PYSTATE
}
state_get() { # state_get <step> — its status tonight, or nothing
  python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1]))["steps"][sys.argv[2]]["status"])
except Exception: pass' "$NIGHT_STATE" "$1" 2>/dev/null || true
}
# A run that died left its step « running »: say it, then redo it.
if [ -s "$NIGHT_STATE" ]; then
  dead_steps=$(python3 -c 'import json,sys
e=json.load(open(sys.argv[1]))["steps"]
print(" ".join(k for k,v in e.items() if v.get("status")=="running"))' "$NIGHT_STATE" 2>/dev/null || true)
  [ -n "$dead_steps" ] && echo "$LOG_PREFIX: resume: the last run of $NIGHT_ID died during: $dead_steps — redoing it"
  for s in $dead_steps; do state_set "$s" failed "run died during this step"; done
fi
# run_step <step> <command...> — runs one step of the night and records it. A step
# signals failure the way they all do (fail=1, a line in the summary): fail is
# zeroed around the call to see THIS step's verdict, then folded back.
run_step() {
  local step=$1; shift
  if [ "${NIGHT_RESUME:-1}" = 1 ] && [ "$(state_get "$step")" = "done" ]; then
    summary+=("$step: already done this night (resume, $NIGHT_STATE)")
    return 0
  fi
  local f0=$fail n0=${#summary[@]} status reason
  state_set "$step" running
  fail=0
  "$@"
  reason=$(printf '%s; ' "${summary[@]:$n0}"); reason=${reason%; }
  if [ "$fail" = 1 ]; then status=failed
  elif [[ "$reason" == *skipped* || "$reason" == *"not in the shadow"* ]]; then status=skipped
  else status="done"; fi
  state_set "$step" "$status" "$reason"
  [ "$f0" = 1 ] && fail=1
  return 0
}
# set by run_session_b; declared here so `set -u` cannot bite on a path
# where that function returns early
fleet_published=0

# NOTE (2026-08-08): vendor and model names were briefly banned here and
# are now allowed on purpose — the fleet drawing names the actual hardware
# at the user's request. Everything else below still applies: real
# hostnames of the router and the NAS, domains, addresses and MACs never
# cross.
#
# The private half of the fleet seed's gate. Session A writes fleet.json
# from a document full of real names; this denylist is the same shape the
# *-iac sanitizers' verification gates use, and it lives here — in a
# private repo — precisely because listing what must never ship IS the
# decoder ring. The public half (scan-public.py's positive allowlist) runs
# on top of it; either one failing means the seed does not get published.
fleet_denylist_clean() { # fleet_denylist_clean <file>
  local hits
  # Models are allowed on every device, the firewall and NAS included
  # (2026-08-08): that hardware is already visible in the published rack
  # photographs, so redacting it here cost accuracy and bought nothing.
  # Serials and firmware versions remain out — a photo does not show a
  # patch level, and that is the detail that times an exploit.
  #
  # Since 2026-10-18 the lab's machines publish under their real names
  # (scripts/host-map.env says why); only the router and the NAS keep
  # an alias, so only those two are refused here (automatron went public on
  # 2026-10-19).
  #
  # Real hostnames are checked against NAME FIELDS ONLY, not the whole
  # file. Some of them are ordinary French words, so a whole-file grep cannot
  # tell a leaked hostname from correct prose, and it proved it by refusing a
  # seed for a sentence about an energy programme's gateway (2026-08-08).
  # Anything with no innocent reading — addresses, MACs — is still matched
  # everywhere below.
  #
  # The names themselves come from the host map (HOST_MAP of host-map.env),
  # which lives with the private values. No map, or a map that names nothing,
  # REFUSES the seed: a gate that cannot check must not pass.
  local map=""  cand
  for cand in "${LAB_HOST_MAP:-}" \
              "${DIAGRAM_SYNC_HOME:-$(cd "$(dirname "$0")" && pwd)}/host-map.env" \
              "$HOME/git/ludorl82/nixos-iac-private/scripts/host-map.env" \
              "$HOME/git/ludorl82/nixos-iac/scripts/host-map.env"; do
    [ -n "$cand" ] && [ -r "$cand" ] && { map="$cand"; break; }
  done
  if [ -z "$map" ]; then
    echo "$LOG_PREFIX: fleet seed gate: no host map readable, cannot check the names" >&2
    return 1
  fi
  if python3 - "$1" "$map" <<'PYGATE'
import json, re, sys
# The real names of HOST_MAP=( "real:alias" ... ), up to its closing paren.
names, inside = set(), False
for line in open(sys.argv[2]):
    t = line.strip()
    if t.startswith("HOST_MAP=("):
        inside = True
        continue
    if inside and t.startswith(")"):
        break
    if inside and not t.startswith("#"):
        names.update(real.lower() for real, _ in re.findall(r'"([^":]+):([^"]+)"', t))
if not names:
    print("host map names no host: cannot check")
    sys.exit(0)
HOSTS = re.compile(r"\b(" + "|".join(sorted(map(re.escape, names))) + r")\b", re.I)
problems = []
try:
    d = json.load(open(sys.argv[1]))
except Exception as e:
    problems.append(f"unparseable JSON: {e}")
    d = {}
for x in d.get("devices", []):
    name = str(x.get("name", ""))
    if HOSTS.search(name):
        problems.append(f"real hostname as device name: {name}")
    if x.get("hostedBy") and HOSTS.search(str(x["hostedBy"])):
        problems.append(f"real hostname in hostedBy: {x['hostedBy']}")
if problems:
    print("; ".join(problems))
    sys.exit(0)
sys.exit(1)
PYGATE
  then
    echo "$LOG_PREFIX: fleet seed structural gate hit" >&2
    return 1
  fi

  # Things with no innocent reading, anywhere in the file.
  # Domains and private (RFC 1918) addresses left this list on 2026-12-19:
  # they publish as they are (Ludo's call). MACs and global IPv6 addresses
  # (2000::/3) stay.
  hits=$(grep -nEi \
    -e '([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}' \
    -e '\b(2[0-9a-f]{3}|3[0-9a-f]{3}):[0-9a-f]{1,4}:' \
    "$1" || true)
  [ -z "$hits" ] && return 0
  echo "$LOG_PREFIX: fleet seed denylist hit:" >&2
  echo "$hits" | head -10 >&2
  return 1
}

log() { echo "$LOG_PREFIX: $*"; }
notify() { # notify <title> <body>
  [ -n "$NTFY_TOKEN" ] || { log "no ntfy token — skipping notify: $1"; return 0; }
  curl -fsS -m 10 -H "Authorization: Bearer $NTFY_TOKEN" -H "Title: $1" \
    -d "$2" "$NTFY_URL" >/dev/null || true
}
kuma() { # kuma <status> <msg> [url]  — the chain's monitor (#57) unless a url is given
  local url="${3:-$KUMA_PUSH_URL}"
  [ -n "$url" ] && \
    curl -fsS -m 10 "$url?status=$1&msg=$(python3 - "$2" <<'PY'
import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))
PY
)" >/dev/null || true
}

# ONE ALERT PER LETTER (2026-12-12). The night used to speak with one voice:
# one Kuma monitor (#57, « nightly-diagram-sync ») and one ntfy titled
# « Nightly diagram sync FAILED » for four jobs, so a phone buzz never said
# WHICH job broke — you opened the log to learn it was B. Now each letter of
# scripts/night/README.md has its own Kuma push monitor and its own ntfy, titled
# with its letter: A keeps #57 (renamed), B, C and D read their push URL from
# ~/.config/kuma-nuit-<b|c|d>-push (imperative console state, like #57's). A
# letter whose file is missing falls back to #57, so nothing goes unreported
# before its monitor exists. The shadow run keeps its single monitor.
declare -A LETTER_NAME=(
  [A]="Réconciliation du réseau (current-state.md)"
  [B]="Dessin de l'architecture du site"
  [C]="Disposition physique (retirée : dans current-state.md depuis le 2026-12-12)"
  [D]="Dessin des baies du site"
)
kuma_url_for() { # kuma_url_for <lettre> — that letter's push URL
  local v="KUMA_PUSH_URL_$1" f
  if [ -n "${!v:-}" ]; then echo "${!v}"; return 0; fi
  # return 0, never a bare return: in the EXIT trap a bare return gives back
  # the status the script died with, and set -e ends the trap there
  if [ "$1" = A ] || [ "$NIGHT_SHADOW" = 1 ]; then echo "$KUMA_PUSH_URL"; return 0; fi
  f="$HOME/.config/kuma-nuit-$(tr 'A-Z' 'a-z' <<<"$1")-push"
  if [ -s "$f" ]; then cat "$f"; else echo "$KUMA_PUSH_URL"; fi
}
# letters_of <summary line> — the letters a summary line speaks for. The
# generated tables and the weekly recall belong to A (current-state.md); the
# fleet seed and the shared site build to the drawings; cost/hosted to none.
letters_of() {
  case "$1" in
    "A+C:"*)                     echo "A C" ;;
    "A:"*|tables*|recall*)       echo A ;;
    "C:"*)                       echo C ;;
    "B/D:"*|"seed, B, D:"*)      echo "B D" ;;
    "B:"*|"index:"*)             echo B ;;
    "D:"*|"seed:"*)              echo D ;;
    *)                           echo "" ;;
  esac
}
# B/D's shared lines (the one build, the one commit) speak for whichever of
# the two this run does
BD_LABEL="B/D"
if wants B && ! wants D; then BD_LABEL="B"; elif wants D && ! wants B; then BD_LABEL="D"; fi
# line_failed <ligne> — the words every failing summary line carries
line_failed() {
  grep -qE 'FAILED|failed|REFUSED|unreachable|WARNING|échec|DIED|died' <<<"$1"
}
# report_per_letter — one Kuma push and at most one ntfy per letter.
# A letter is DOWN when one of its lines failed. A failure no letter claims
# (fail=1 and nothing attributed) puts every letter down: it is the chain
# itself that broke. ntfy rings as before, but per letter: on a failure, on a
# drift-gate skip, or when something was written.
report_per_letter() {
  local L line ls shared="" orphaned=0 url alert_body title
  local -A lines=() down=() url_status=() url_msg=()
  for line in "${summary[@]}"; do
    ls=$(letters_of "$line")
    # the hardware check and the VM placement alarm on their own monitor
    # (run_hardware), never here
    case "$line" in hardware:*|placement:*) shared+="$line; "; continue ;; esac
    if [ -z "$ls" ]; then
      shared+="$line; "
      if line_failed "$line"; then orphaned=1; fi
      continue
    fi
    for L in $ls; do
      lines[$L]+="$line; "
      if line_failed "$line"; then down[$L]=1; fi
    done
  done
  if [ "$fail" = 1 ] && [ "${#down[@]}" = 0 ]; then orphaned=1; fi
  for L in $LETTER_LIST; do
    if [ "$orphaned" = 1 ]; then down[$L]=1; fi
    alert_body="${lines[$L]:-rien ce soir; }${shared:+— $shared}"
    # several letters may share one URL (the fallback to #57): push it once,
    # down if any of them is down
    url=$(kuma_url_for "$L")
    if [ -n "$url" ]; then
      if [ -n "${down[$L]:-}" ]; then url_status[$url]=down
      elif [ -z "${url_status[$url]:-}" ]; then url_status[$url]=up; fi
      url_msg[$url]+="$L: $alert_body "
    fi
    title="$L — ${LETTER_NAME[$L]}"
    if [ -n "${down[$L]:-}" ]; then
      notify "$title : ÉCHEC" "$alert_body"
    else
      case "${lines[$L]:-}" in
        *"skipped (not-green"*) notify "$title : sautée (dérive)" "$alert_body" ;;
        *reconciled*|*refreshed*|*redrawn*) notify "$title" "$alert_body" ;;
      esac
    fi
  done
  for url in "${!url_status[@]}"; do kuma "${url_status[$url]}" "${url_msg[$url]}" "$url"; done
}
# all_letters <status> <msg> — the whole chain at once (it died, or had
# nothing to do): every letter's monitor hears it; the caller sends ONE ntfy
all_letters() {
  local L url; local -A seen_url=()
  for L in $LETTER_LIST; do
    url=$(kuma_url_for "$L")
    [ -n "$url" ] && [ -z "${seen_url[$url]:-}" ] || continue
    seen_url[$url]=1; kuma "$1" "$2" "$url"
  done
}

# A push loses to whoever pushed first, and both checkouts here are shared:
# labo with every other session on this console, the site clone with
# anything else moving `dev`. On 2026-08-08 session B redrew the diagram,
# committed it, lost the push race, and the scratch dir took the only copy
# with it — the driver never noticed. Rebase onto the remote and retry; a
# conflict is NOT ours to resolve, so abort and say so.
#
#   push_rebase <repo-dir> <remote> <branch>
push_rebase() {
  # <dst> is optional and defaults to <branch>. It exists for the reconcile
  # sessions, which commit on a DETACHED worktree and must push `HEAD:master`
  # — a worktree cannot check out master while the shared checkout has it.
  local dir="$1" remote="$2" branch="$3" dst="${4:-$3}" attempt
  for attempt in 1 2 3; do
    if git -C "$dir" push -q "$remote" "$branch:$dst" 2>/dev/null; then
      return 0
    fi
    git -C "$dir" fetch -q "$remote" "$dst" || return 1
    # autostash is not optional here: session B leaves architecture.json
    # regenerated-but-unstaged (it is a byproduct, never committed), and a
    # plain rebase refuses outright — "cannot rebase: You have unstaged
    # changes". Without this, every push race looked like a content conflict.
    if ! git -C "$dir" -c rebase.autoStash=true rebase -q "$remote/$dst" 2>/dev/null; then
      git -C "$dir" rebase --abort 2>/dev/null || true
      log "push to $remote/$dst conflicts with the remote — not resolving"
      return 1
    fi
    log "push race on $remote/$dst — rebased, retrying ($attempt)"
  done
  return 1
}

# Save work that is about to be thrown away by a guard, BEFORE the caller
# returns and the scratch clone evaporates. A redraw costs two model sessions
# and a build; a tripped guard should cost the night, not the work.
#
# Deliberately NOT called on a scan-public failure: that gate fires on content
# that may not be publishable, and the point is to stop it, not to file it.
#
#   rescue_worktree <repo-dir> <tag> <file...>   -> sets $RESCUED (or "")
RESCUED=""
rescue_worktree() {
  local dir="$1" tag="$2"; shift 2
  RESCUED=""
  mkdir -p "$RESCUE_DIR"
  local out="$RESCUE_DIR/$tag-$(date -u +%Y%m%dT%H%M%SZ).patch"
  # diff against HEAD so it catches the change whether or not it got staged
  if git -C "$dir" diff HEAD -- "$@" > "$out" 2>/dev/null && [ -s "$out" ]; then
    log "work saved before refusing: git apply $out"
    RESCUED="$out"
  else
    rm -f "$out"
  fi
}

# The structural delta, as a section appended to a drawing prompt. The prompt
# files stay the single source of the task; this only adds what the driver
# measured tonight, so the session is told what moved instead of hunting for
# it. No delta file (the script could not tell) means no section at all.
#
#   delta_section <delta.json>   -> prompt text on stdout
delta_section() {
  [ -s "$1" ] || return 0
  python3 - "$1" <<'PYDELTA'
import json, sys
d = json.load(open(sys.argv[1]))
print("\n\n## What the driver measured tonight (diagram-delta.py)\n")
if d.get("changes"):
    print(f"Since the last drawing (commit {d.get('base')}), the structure of the "
          "data changed as follows:\n")
    for c in d["changes"]:
        print(f"- {c}")
    # only the architecture session has snapshots to check prose against;
    # the rack session sees fleet.json and nothing else
    if d.get("component") == "B":
        print("\nThis is a computed list, not a complete one: also check "
              "the prose claims against the snapshots.")
elif d.get("component") == "B":
    print("Nothing structural changed in the data since the last "
          "drawing. Still check the claims written in prose against "
          "the snapshots; if they are still true, change nothing.")
else:
    print("Nothing structural changed in fleet.json since the last "
          "drawing: if the racks already show it faithfully, change nothing.")
PYDELTA
}

# --------------------------------------------------------------------------
# The delta for A and C — what moved since THIS session last looked
# --------------------------------------------------------------------------
#
# B and D have been told what changed since their last drawing since the
# beginning; A and C never were. They are handed four IaC repos and a long
# prose document and left to discover the difference by reading, which is
# where the wall clock goes: 62 and 81 minutes on two runs that cost $0.48 and
# $0.70 of model. On 2026-09-16 both runs did real work in exactly one of the
# two sessions and the other read everything to conclude "already matched" —
# the morning run for C, the midday one for A. Which of the two has work is
# luck, because the gate above fires them together on "some private repo
# moved", and neither is told which one or why.
#
# So tell them. Same shape as delta_section: the prompt file stays the single
# source of the task, this only appends what the driver measured.
#
# PER-SESSION STATE, NOT THE RUN'S. $STATE holds the last run's repo heads;
# advancing a session's base when the session did not complete would silently
# swallow the commits it never saw. So each session keeps its own file,
# written only on a clean finish.
#
# A PERIODIC FULL PASS, and this is the honest part. A delta narrows attention
# to what moved, so a contradiction that was already in the document before
# the window stays there. Today's read-everything pass would eventually catch
# it. Dropping that outright would trade an hour a night for a slower rot, so
# every FULL_EVERY_DAYS the session is handed no delta at all and reads the
# way it does now. Six cheap nights, one thorough one.
#
# It also falls back to a full pass when the delta is not a shortcut: no state
# yet, the document itself was edited by hand (the session reconciles the two
# sides, so a change on either side reopens the question), or more than
# DELTA_FILE_CAP files moved.
FULL_EVERY_DAYS="${FULL_EVERY_DAYS:-7}"
DELTA_FILE_CAP="${DELTA_FILE_CAP:-150}"

# Where reconcile sessions get their private view of the repos. Under the
# state dir, not /tmp: a view left by a killed run must still be there for the
# next run to rescue, and /tmp is exactly what a reboot takes first.
VIEWS_DIR="$STATE_DIR/views"

#   drop_view <view> -> removes the worktree registration and the directory
#   view_repos -> the repos a session's view is cut from: every PRIMARY checkout in
#   GIT_BASE (a directory with its own .git; a worktree has a .git FILE and is
#   somebody's unmerged work, which is not evidence about the lab), except the doc
#   repo and its old name, which the view cuts separately.
view_repos() {
  local e n
  for e in "$GIT_BASE"/*; do
    n=$(basename "$e")
    case "$n" in labo | labo-* | net-cfgs | net-cfgs-*) continue ;; esac
    [ -d "$e/.git" ] && echo "$n"
  done
  return 0
}

#   origin_ref <repo> -> the remote default branch's tip as last fetched (the same
#   master-then-main rule as the heads the run is judged against), or fails
origin_ref() {
  local r
  for r in origin/master origin/main; do
    git -C "$GIT_BASE/$1" rev-parse -q --verify "$r" 2>/dev/null && return 0
  done
  return 1
}

drop_view() {
  [ -d "$1" ] || return 0
  local r
  git -C "$GIT_BASE/labo" worktree remove --force "$1/labo" 2>/dev/null || true
  for r in $(view_repos); do
    # Never on a symlink: a view cut by an older run linked the shared checkout
    # itself, and a worktree remove must not be pointed at that.
    [ -L "$1/$r" ] || git -C "$GIT_BASE/$r" worktree remove --force "$1/$r" 2>/dev/null || true
  done
  rm -rf "$1"
  git -C "$GIT_BASE/labo" worktree prune 2>/dev/null || true
  for r in $(view_repos); do git -C "$GIT_BASE/$r" worktree prune 2>/dev/null || true; done
}

#   sweep_views <label> <file> -> rescue and remove views a dead run left behind
#
# Safe because of the run lock: no other run can own a view right now, so any
# view that exists belongs to a run that died. Its edit is kept as a patch in
# RESCUE_DIR before the directory goes — the 2026-09-16 leftover was a correct
# reconciliation, and throwing that away silently would be its own kind of loss.
sweep_views() {
  mkdir -p "$VIEWS_DIR"
  local v
  for v in "$VIEWS_DIR/$1".*; do
    [ -d "$v" ] || continue
    if [ -d "$v/labo" ]; then
      rescue_worktree "$v/labo" "orphan-$1" "$2"
      [ -n "$RESCUED" ] && summary+=("$1: a dead run's edit was rescued: $RESCUED")
    fi
    drop_view "$v"
  done
}

#   netcfgs_ref -> the remote branch every reconcile session starts from
netcfgs_ref() {
  local r
  for r in origin/master origin/main; do
    git -C "$GIT_BASE/labo" rev-parse -q --verify "$r" >/dev/null 2>&1 && { echo "$r"; return; }
  done
  echo HEAD
}

#   session_base <label>  -> prints "full <epoch>" + "<repo> <sha>" lines, or nothing
session_base() { cat "$STATE_DIR/seen-$1" 2>/dev/null || true; }

#   session_heads <doc-file> -> the current heads this session is judged against
session_heads() {
  local r
  for r in "${PRIVATE_REPOS[@]}"; do
    printf '%s %s\n' "$r" "$(git -C "$GIT_BASE/$r" rev-parse -q --verify origin/master 2>/dev/null \
                             || git -C "$GIT_BASE/$r" rev-parse origin/main)"
  done
  # The document is the other side of the reconciliation. A hand edit to it
  # can make it disagree with repos that never moved, so it counts as an input.
  # The remote's copy, not the shared checkout's: the session reconciles a
  # worktree cut from origin, and a person's unpushed edit in the shared
  # checkout is not something tonight's session will ever see.
  printf 'doc %s\n' "$(git -C "$GIT_BASE/labo" log -1 --format=%H "$(netcfgs_ref)" -- "$1" 2>/dev/null || echo none)"
}

#   private_delta <label> <doc-file> -> prompt text on stdout ("" = full pass)
#
# STDOUT IS THE PROMPT. Every diagnostic below goes to stderr, or it is
# appended to the model's instructions instead of the job log — a prompt that
# quietly grows a line like "no previous pass on record" reads as an
# instruction, and nothing would have complained.
private_delta() {
  local label="$1" doc="$2"
  local base; base=$(session_base "$label")
  [ -n "$base" ] || { log "$label: no previous pass on record — reading everything" >&2; return 0; }

  local full_at; full_at=$(awk '$1=="full"{print $2}' <<<"$base")
  local age=$(( $(date +%s) - ${full_at:-0} ))
  if [ "$age" -ge $(( FULL_EVERY_DAYS * 86400 )) ]; then
    log "$label: last full pass was $(( age / 86400 ))d ago — reading everything" >&2
    return 0
  fi

  local heads; heads=$(session_heads "$doc")
  if [ "$(awk '$1=="doc"{print $2}' <<<"$heads")" \
     != "$(awk '$1=="doc"{print $2}' <<<"$base")" ]; then
    log "$label: $doc changed since the last pass — reading everything" >&2
    return 0
  fi

  local body="" files=0 r old new n
  for r in "${PRIVATE_REPOS[@]}"; do
    old=$(awk -v k="$r" '$1==k{print $2}' <<<"$base")
    new=$(awk -v k="$r" '$1==k{print $2}' <<<"$heads")
    [ -n "$old" ] || { log "$label: no base for $r — reading everything" >&2; return 0; }
    [ "$old" = "$new" ] && continue
    git -C "$GIT_BASE/$r" cat-file -e "$old^{commit}" 2>/dev/null \
      || { log "$label: base $old is gone from $r — reading everything" >&2; return 0; }
    n=$(git -C "$GIT_BASE/$r" diff --name-only "$old..$new" 2>/dev/null | wc -l)
    files=$(( files + n ))
    body+="### $r ($old..$new, $n fichier(s))"$'\n'
    body+="$(git -C "$GIT_BASE/$r" log --format='- %h %s' "$old..$new" 2>/dev/null)"$'\n'
    body+="$(git -C "$GIT_BASE/$r" diff --name-only "$old..$new" 2>/dev/null | sed 's/^/    /')"$'\n\n'
  done

  if [ "$files" -gt "$DELTA_FILE_CAP" ]; then
    log "$label: $files files moved, past the $DELTA_FILE_CAP cap — reading everything" >&2
    return 0
  fi

  if [ "$files" = 0 ]; then
    # NOTHING MOVED: the session is not started at all.
    #
    # Telling a model "nothing changed, say so in one sentence" still costs a
    # session, and a session is not cheap here. Measured from the transcripts
    # on 2026-09-16: every session runs 80-160 turns at ~10 s a turn, so the
    # floor is 14 minutes even for D, which receives a delta and reads one
    # JSON file. Four sessions ARE the hour — 61.8, 81.6 and 60.6 minutes of
    # session against 62, 81 and 61 minutes of job.
    #
    # So the cheap answer is the one D has had all along: do not start it.
    # Nothing moved in the four repos and nobody touched the document, and
    # the previous pass only banked its base after finishing cleanly — so
    # there is nothing a session could find that the last one did not.
    log "$label: nothing moved since its last pass — no session" >&2
    return 3
  else
    # The header is printed HERE and not above the test: on the "nothing
    # moved" path stdout must stay empty, because stdout is the prompt and the
    # caller reads it to decide whether a session runs at all.
    printf '%s' "

## What the driver measured tonight

INCREMENTAL pass. Your last pass already reconciled \`$doc\` against the
repos; since then, nobody edited the document by hand. Here is everything
that moved in the repos since that pass."
    printf '%s' "

$body
This is a COMPUTED and complete list of the commits, not a summary: what is
not in it has not changed since your last pass. Focus your reading there.
If none of it contradicts the document, change nothing.

A full pass, without this list, comes back anyway every
$FULL_EVERY_DAYS days.
"
  fi
}

#   remember_pass <label> <doc-file> <full|delta>
remember_pass() {
  local label="$1" doc="$2" kind="$3" full_at
  if [ "$kind" = full ]; then
    full_at=$(date +%s)
  else
    # `|| true`: no state yet is a normal first night for the local author,
    # whose first pass is banked as a delta until its rotation goes round
    full_at=$(awk '$1=="full"{print $2}' "$STATE_DIR/seen-$label" 2>/dev/null || true)
    full_at="${full_at:-$(date +%s)}"
  fi
  { echo "full $full_at"; session_heads "$doc"; } > "$STATE_DIR/seen-$label"
}

#   night_words <label> <out-file> — the words tonight's commits touched, for the
#   local session's claim selection (scripts/night/selection.py): every path
#   component of every file changed since this session's base, split on / . _
#   Empty when there is no base (selection then runs on rotation alone).
# Pass-1 budget per session, in minutes. A (current-state.md, ~1 300
# affirmations) gets 90: on llama-server without reasoning a claim costs
# ~12.4 s (measured 2026-12-11, 80 claims in 16.5 min), so ~430 a night and
# the rotation round in about three nights. Since 2026-12-12 A also carries
# the ~210 claims of the « Physical layout » section (physical-layout.md was
# merged in, C retired), so it gets C's 25 minutes on top: 115. Raised to 150
# on 2026-12-14 at Ludo's request: at 115 the night of 2026-12-14 judged 816 of
# 1 488 claims and A took 116 min end to end (04:45 → 06:41). 150 still ends A
# near 07:20 and B+D near 07:30, before the 08:00 queue (qwen4 on the same bob).
# Since 2026-12-15 A starts at 02:50 and B at 03:05: they end near 05:45, and
# the queue (night-queue.sh, which waits for the same turn.lock) by ~06:30.
# The Cronicle event's kill sits well above it (timeout 23400 s, 6.5 h), and the
# lease on bob is computed from this value.
# NIGHT_P1_MIN still overrides both. Back to less once luna's 3050 lets bob run
# lots in parallel (-np 3 ran out of VRAM on card 1, 2026-12-11).
night_p1_min() {
  case "$1" in
    A) echo "${NIGHT_P1_MIN_A:-${NIGHT_P1_MIN:-150}}" ;;
    *) echo "${NIGHT_P1_MIN_C:-${NIGHT_P1_MIN:-25}}" ;;
  esac
}

night_words() {
  local label="$1" out="$2" base heads r old new
  : > "$out"; mkdir -p "$STATE_DIR/logs"
  base=$(session_base "$label")
  [ -n "$base" ] || return 0
  heads=$(session_heads "$3")
  for r in "${PRIVATE_REPOS[@]}"; do
    old=$(awk -v k="$r" '$1==k{print $2}' <<<"$base")
    new=$(awk -v k="$r" '$1==k{print $2}' <<<"$heads")
    [ -n "$old" ] && [ "$old" != "$new" ] || continue
    # A base that is gone from the clone (k3s-iac got a new history on
    # 2026-12-20, and its clone with it) has no diff to offer: `git diff`
    # exits 128 on it, and under pipefail that killed session A the next
    # night. No words for that repo; private_delta already reads everything.
    git -C "$GIT_BASE/$r" cat-file -e "$old^{commit}" 2>/dev/null || continue
    # only the files whose change the document could state (paths.py:
    # no README, test, flake.lock, image bump or comment-only diff); the
    # rest wait for the rotation like everything else. Without the script,
    # or if it fails, every changed file counts, as before.
    { python3 -I "$NIGHT_DIR/paths.py" "$GIT_BASE/$r" "$old" "$new" 2>>"$STATE_DIR/logs/paths.err" \
        || git -C "$GIT_BASE/$r" diff --name-only "$old..$new" 2>/dev/null || true; } \
      | tr '/._' '\n\n\n' >> "$out"
  done
  # The document's own changed lines since the last pass (Opus's morning
  # fixes, a hand edit): `@ligne:<a>-<b>` in the new copy, the one the session
  # reads. selection.py puts the affirmations on those lines first. A pure
  # deletion marks the line it happened after.
  old=$(awk '$1=="doc"{print $2}' <<<"$base"); new=$(awk '$1=="doc"{print $2}' <<<"$heads")
  if [ -n "$old" ] && [ "$old" != none ] && [ -n "$new" ] && [ "$old" != "$new" ]; then
    git -C "$GIT_BASE/labo" diff -U0 "$old" "$new" -- "$3" 2>/dev/null \
      | sed -n 's/^@@ -[0-9,]* +\([0-9]*\)\(,\([0-9]*\)\)\{0,1\} @@.*/\1 \3/p' \
      | while read -r a n; do
          n="${n:-1}"; [ "$n" = 0 ] && n=2
          echo "@ligne:$a-$(( a + n - 1 ))"
        done >> "$out"
  fi
  sort -u -o "$out" "$out"
}

# One author function for the four sessions, so the backend is chosen in one
# place and every call site reads the same. Both backends get the same prompt
# text, the same working directory and the same shell allowlist (expressed
# for each tool in its own syntax); what differs is the harness.
#
#   run_author <label> <dir> <prompt-text> <turns> <wall> <shell-cmd>...
#
# Qwen Code flags, each earned on the bench: --bare (its default request is
# 20k tokens of tool schemas plus a hidden memory-writing subagent; --bare is
# 4.7k and none of that); --exclude-tools for the three --bare leaves that no
# session needs; --approval-mode auto-edit with an explicit --allowed-tools
# list (NB: its allowlist gates edits and "risky" commands only — read-only
# shell such as cat/ls/grep runs regardless, which is the same boundary the
# Claude sessions had, since Read was never restricted either);
# --max-session-turns (exit 53) and --max-wall-time (exit 55) so a runaway
# agent ends as a labelled failure, not a hung job. The API key goes in the
# ENVIRONMENT of that one process, never on its command line.
#
# The ledger: Qwen Code appends one JSON line per session to
# $QWEN_HOME/.qwen/usage_record.jsonl, with input/cached/output tokens. That
# is what the cost in the summary is computed from — not from a counter of
# our own, which the bench showed undercounts by 3x when a model reports no
# cache and burns tokens re-reading.
QWEN_COST_USD=0
qwen_settings() {
  mkdir -p "$QWEN_HOME/.qwen"
  # Rewritten every time, not only when missing: the window follows the
  # server's slot (196608 since 2026-12-21, two slots; compacts at ~76 %, as
  # 300000 did at 384k and 200000 at 256k), and a file kept from before would
  # hold the old one.
  cat > "$QWEN_HOME/.qwen/settings.json" <<'JSON'
{
  "privacy": { "usageStatisticsEnabled": false },
  "model": { "generationConfig": { "contextWindowSize": 150000 } },
  "memory": { "enableManagedAutoMemory": false, "enableManagedAutoDream": false,
              "enableAutoSkill": false, "enableTeamMemory": false }
}
JSON
}
qwen_ledger_cost() { # cost of the LAST ledger line, in USD, printed
  python3 - "$QWEN_HOME/.qwen/usage_record.jsonl" \
    "$QWEN_PRICE_IN" "$QWEN_PRICE_CACHED" "$QWEN_PRICE_OUT" \
    "$QWEN_FLASH_PRICE_IN" "$QWEN_FLASH_PRICE_CACHED" "$QWEN_FLASH_PRICE_OUT" <<'PY'
import json, sys
try:
    last = open(sys.argv[1]).read().strip().splitlines()[-1]
    models = json.loads(last)["models"]
except Exception:
    print("0.00"); sys.exit()
max_p, flash_p = tuple(map(float, sys.argv[2:5])), tuple(map(float, sys.argv[5:8]))
usd = 0.0
for name, u in models.items():
    pin, pcached, pout = flash_p if "flash" in name else max_p
    cached = u.get("cachedTokens", 0)
    usd += ((u["inputTokens"] - cached) * pin + cached * pcached + u["outputTokens"] * pout) / 1e6
print(f"{usd:.2f}")
PY
}
# KEEP THE REQUEST THE FILTER REFUSED, AND ONLY THAT ONE (2026-09-17).
#
# Session C was refused three times in two days, and the refused requests
# could not be studied afterwards: rebuilt from Qwen Code's chat record and
# replayed 17 times against the same model — in its exact envelope, tools and
# streaming included, with and without the reasoning, up to a full generation —
# not one of them was refused again. Either the filter is not deterministic or
# the rebuild missed something, and only the request as sent can tell which.
#
# So every session logs its API calls (--openai-logging), and this keeps the
# ones whose ERROR is the content filter — judged on the logged error field,
# never by grepping the file: a session that reads this script or history.md
# carries the marker in its request text. Everything else is deleted: a
# session resends its whole conversation on every request, so a full log is
# tens of MB a night. The log holds the private documents, not the key
# (checked); it never leaves the console, 0700, pruned after seven days.
#
#   keep_refused_requests <label> <request-log dir>
keep_refused_requests() {
  local label="$1" dir="$2" kept
  [ -d "$dir" ] || return 0
  kept=$(python3 - "$dir" "$REFUSED_DIR" <<'PY' || true
import glob, json, os, shutil, sys
src, dst = sys.argv[1:3]
for f in sorted(glob.glob(os.path.join(src, "*.json"))):
    try:
        err = json.load(open(f)).get("error")
    except Exception:
        continue
    if err and "DataInspectionFailed" in json.dumps(err):
        os.makedirs(dst, mode=0o700, exist_ok=True)
        to = os.path.join(dst, os.path.basename(src) + "-" + os.path.basename(f))
        shutil.move(f, to)
        print(to)
PY
)
  rm -rf "$dir"
  if [ -d "$REFUSED_DIR" ]; then find "$REFUSED_DIR" -type f -mtime +7 -delete 2>/dev/null || true; fi
  [ -z "$kept" ] || log "$label: refused request kept for study: $kept"
  return 0
}
# B and D through OpenCode on bob's qwen4 (AUTHOR_PUBLIC=local). Same contract
# as the Qwen Code branch: same prompt, same working directory, the same shell
# allowlist, a step ceiling and a wall clock. Its config lives in a HOME of its
# own, rebuilt every run, so Ludo's own OpenCode setup is never read or touched.
#   run_author_opencode <label> <dir> <prompt> <steps> <wall> <shell-cmd>...
run_author_opencode() {
  local label="$1" dir="$2" prompt="$3" steps="$4" wall="$5"; shift 5
  local oh="$STATE_DIR/opencode-$label" rc=0 stamp out
  [ "${wall%m}" -gt "$LOCAL_WALL_MIN" ] 2>/dev/null && wall="${LOCAL_WALL_MIN}m"
  curl -fsS -m 15 "$LOCAL_BASE/models" 2>/dev/null | grep -Eq "\"$LOCAL_MODEL(:latest)?\"" \
    || { log "$label: bob or $LOCAL_MODEL unreachable at $LOCAL_BASE — no hosted fallback, by design"; return 4; }
  rm -rf "$oh"; mkdir -p "$oh" "$STATE_DIR/logs"
  # a ready-made plugin install, so OpenCode has nothing to npm-install in the
  # background while the session runs (scripts/night/oc-template.sh says why)
  "$OC_TEMPLATE_CMD" seed "$OC_TEMPLATE_DIR" "$oh"
  stamp="$label-$(date -u +%Y%m%dT%H%M%SZ)"; out="$STATE_DIR/logs/$stamp.jsonl"
  python3 - "$oh/opencode.json" "$LOCAL_BASE" "$LOCAL_MODEL" "$steps" \
      "$PROMPTS_DIR/opencode-author.md" "$@" <<'OCJSON'
import json, sys
out, base, model, steps, prompt_file = sys.argv[1:6]
cmds = sys.argv[6:]
# OpenCode applies the LAST matching rule: the catch-all deny goes first.
bash = {"*": "deny"}
bash.update({c: "allow" for c in cmds})
cfg = {"$schema": "https://opencode.ai/config.json", "autoupdate": False, "share": "disabled",
  # NO SNAPSHOTS (2026-12-07): OpenCode copies the working directory into a shadow
  # git store before the first tool. Over the site and its node_modules that took
  # 2.5 min and 10.8 GiB, and the console (14 GiB) killed the session. Off: 780 MiB.
  "snapshot": False,
  # NO REASONING (2026-12-11). Under Ollama, qwen4 did not reason here;
  # llama-server reasons by default. The night of the 11th paid 5 times more
  # tokens per step for it (761 against 154): A judged 80 claims instead of 360.
  # The model's « options » → reasoning_effort: "none" in every request
  # (checked by capturing what OpenCode sends).
  "provider": {"bob": {"npm": "@ai-sdk/openai-compatible", "name": "bob llama.cpp",
     "options": {"baseURL": base, "apiKey": "local"},
     "models": {model: {"name": model, "temperature": True, "reasoning": True, "tool_call": True,
                        "limit": {"context": 196608, "output": 16384},
                        "options": {"reasoningEffort": "none"}}}}},
  "model": f"bob/{model}",
  "tools": {t: False for t in ["webfetch", "websearch", "codesearch", "task", "todowrite", "todoread",
                                "skill", "question", "lsp", "patch", "apply_patch"]},
  "default_agent": "drawing",
  "agent": {"drawing": {"mode": "primary", "description": "night session", "steps": int(steps),
            "prompt": open(prompt_file).read(),
            "permission": {"*": "deny", "read": "allow", "edit": "allow", "glob": "allow",
                           "grep": "allow", "list": "allow", "bash": bash,
                           "external_directory": "deny", "doom_loop": "deny"}}}}
json.dump(cfg, open(out, "w"), indent=1)
OCJSON
  ( cd "$dir" && HOME="$oh" XDG_CONFIG_HOME="$oh/.config" XDG_DATA_HOME="$oh/.local/share" \
      XDG_STATE_HOME="$oh/.local/state" OPENCODE_CONFIG="$oh/opencode.json" OPENCODE_DISABLE_AUTOUPDATE=1 \
      "$MEMORY_GUARD" "${NIGHT_MEM_MAX_MIB:-4096}" \
      timeout "$wall" opencode run --format json --agent drawing "$prompt" < /dev/null > "$out" 2> "$out.err" ) || rc=$?
  # the memory guard's own line (scripts/night/memory-guard.sh), if it fired
  grep -h '^memory-guard:' "$out.err" 2>/dev/null | sed "s/^/$LOG_PREFIX: $label: /" >&2
  "$OC_TEMPLATE_CMD" keep "$OC_TEMPLATE_DIR" "$oh"
  # the model's own closing paragraph, for the job log (never trusted for anything else)
  python3 - "$out" <<'OCSAYS' 2>/dev/null | sed "s/^/$LOG_PREFIX: $label says: /" | head -12
import json, sys
texts = []
for l in open(sys.argv[1]):
    try:
        p = (json.loads(l).get("part") or {})
    except ValueError:
        continue
    if p.get("type") == "text":
        texts.append(p.get("text", ""))
print((texts[-1] if texts else "").strip()[:1500])
OCSAYS
  log "$label: $LOCAL_MODEL on bob (local) via OpenCode"
  [ "$rc" = 124 ] && { log "$label: hit the wall-clock budget ($wall)"; rc=55; }
  find "$STATE_DIR/logs" -name '*.jsonl*' -mtime +7 -delete 2>/dev/null || true
  return "$rc"
}

run_author() {
  local label="$1" dir="$2" prompt="$3" turns="$4" wall="$5"; shift 5
  local rc=0
  if [ "$AUTHOR" = "claude" ]; then
    local model=claude-opus-5 tools="Read,Glob,Grep,Edit,Write" c
    [ "$label" = D ] && model=claude-sonnet-5
    for c in "$@"; do tools+=",Bash($c:*)"; done
    ( cd "$dir" && claude -p "$prompt" --model "$model" --allowedTools "$tools" --max-turns "$turns" ) || rc=$?
  elif [ "$AUTHOR_PUBLIC" = local ] && { [ "$label" = B ] || [ "$label" = D ]; }; then
    run_author_opencode "$label" "$dir" "$prompt" "$turns" "$wall" "$@" || rc=$?
  else
    qwen_settings
    local model="$QWEN_MODEL_PRIVATE"
    case "$label" in B|D) model="$QWEN_MODEL_PUBLIC";; esac
    local allowed=() c
    for c in "$@"; do allowed+=("run_shell_command($c)"); done
    # One name per session, even when two start in the same second — the
    # retry after an API refusal does exactly that, and the second session
    # was overwriting the refused one's transcript (and its kept request).
    local stamp base n=1
    base="$label-$(date -u +%Y%m%dT%H%M%SZ)"; stamp="$base"
    while [ -e "$STATE_DIR/logs/$stamp.json" ]; do n=$((n + 1)); stamp="$base-$n"; done
    local out="$STATE_DIR/logs/$stamp.json"
    local reqlog="$STATE_DIR/requests/$stamp"
    mkdir -p "$STATE_DIR/logs" && mkdir -p -m 700 "$STATE_DIR/requests"
    ( cd "$dir" && HOME="$QWEN_HOME" QWEN_CODE_TELEMETRY_DISABLED=1 OPENAI_API_KEY="$QWEN_API_KEY" \
        qwen -p "$prompt" --auth-type openai --openai-base-url "$QWEN_BASE" -m "$model" \
        -o json --bare --exclude-tools notebook_edit get_goal update_goal \
        --system-prompt "$(cat "$GIT_BASE/nixos-iac/scripts/prompts/qwen-author.md")" \
        --approval-mode auto-edit --allowed-tools "${allowed[@]}" \
        --max-session-turns "$turns" --max-wall-time "$wall" \
        --openai-logging --openai-logging-dir "$reqlog" > "$out" 2> "$out.err" ) || rc=$?
    local usd; usd=$(qwen_ledger_cost)
    QWEN_COST_USD=$(python3 -c "print(f'{$QWEN_COST_USD + $usd:.2f}')")
    # the model's own closing paragraph, for the job log — worth reading when
    # a night went sideways, and never trusted for anything else
    python3 - "$out" <<'PY' 2>/dev/null | sed "s/^/$LOG_PREFIX: $label says: /" | head -12
import json, sys
d = json.load(open(sys.argv[1]))
r = next((x for x in d if x.get("type") == "result"), {}) if isinstance(d, list) else {}
print((r.get("result") or "").strip()[:1500])
PY
    log "$label: $model, $usd USD this session"
    case "$rc" in
      53) log "$label: hit the turn ceiling ($turns)";;
      55) log "$label: hit the wall-clock budget ($wall)";;
    esac
    # AN API REFUSAL IS NOT AGREEMENT, and the CLI will not tell us.
    #
    # 2026-09-16: the hosted model's content filter rejected session C's input
    # outright — `[API Error: 400 InternalError.Algo.DataInspectionFailed]`,
    # $0.00, not one file read. `qwen` still exited 0, so the driver went on to
    # its delta check, saw no file had changed, and reported the most
    # reassuring sentence it owns: "C: already matched the repos".
    #
    # That was always a false positive. It became a DURABLE one the same day,
    # when reconcile_doc started remembering how far each session had read: a
    # session that read nothing advanced its base as though it had read
    # everything, and the next night would skip that window for good.
    #
    # So the transcript is searched for the marker. Any occurrence fails the
    # session, including one that appears after real work: a session that
    # errored part-way has not seen its whole window either, and the only safe
    # thing to do with a partial pass is to refuse to bank it.
    #
    # Only where the CLI speaks, though — the assistant's text and the final
    # result, which is where Qwen Code writes `[API Error: …]`. Not tool
    # results: on 2026-10-02 session A read qwen-voice-bridge.py (it names the
    # filter's code), the marker landed in the transcript as file content, and
    # A was failed twice for reading its window correctly. A transcript that
    # does not parse is still grepped whole: unreadable is not agreement.
    if [ "$rc" = 0 ] && api_refused "$out"; then
      log "$label: the API refused this session — NOT treating silence as agreement"
      rc=60
    fi
    keep_refused_requests "$label" "$reqlog"
  fi
  return "$rc"
}

# Did the API refuse this session? See the comment at its call in run_author.
api_refused() { # api_refused <transcript.json>
  python3 - "$1" <<'PY' 2>/dev/null
import json, re, sys
MARK = re.compile(r"\[API Error|DataInspectionFailed|InternalError\.")
raw = open(sys.argv[1], errors="replace").read()
try:
    d = json.loads(raw)
except ValueError:
    sys.exit(0 if MARK.search(raw) else 1)
if not isinstance(d, list):
    sys.exit(0 if MARK.search(raw) else 1)
said = []
for x in d:
    if not isinstance(x, dict):
        continue
    if x.get("type") == "result":
        said.append(str(x.get("result") or ""))
    elif x.get("type") == "assistant":
        for c in (x.get("message") or {}).get("content") or []:
            if isinstance(c, dict) and c.get("type") == "text":
                said.append(str(c.get("text") or ""))
sys.exit(0 if any(MARK.search(t) for t in said) else 1)
PY
}

# The honesty rule is that the monitor hears from us on EVERY path, not just
# the two we thought of. `set -e` can kill this script between here and the
# reporting block (an unguarded git, a python that isn't there), and until
# 2026-08-08 that death was silent: no kuma push at all, so #57 sat green
# until it went stale hours later. Report on the way out instead.
reported=0
LEASE_HOLDER=""
on_exit() {
  local rc=$?
  # the lease on bob goes first, on every path (it would expire on its own anyway)
  [ -n "$LEASE_HOLDER" ] && "$LEASE_BOB_CMD" release "$LEASE_HOLDER" >/dev/null 2>&1
  # The in-flight marker goes only when this exit is ACCOUNTED FOR: a clean
  # exit, or a failure the end-of-run report already pushed. An unreported
  # death leaves it, so the next run raises it even if the Kuma push below
  # dies in the same signal that is killing this one.
  if [ "$rc" = 0 ] || [ "$reported" = 1 ]; then rm -f "$INFLIGHT"; fi
  [ "$reported" = 1 ] && return
  [ "$rc" = 0 ] && return
  local msg="driver died (exit $rc)$([ ${#summary[@]} -gt 0 ] && printf ' after: %s' "$(printf '%s; ' "${summary[@]}")")"
  log "$msg"   # the Cronicle job log is where this gets diagnosed
  all_letters down "$msg"
  notify "$LETTERS_TITLE : MORTE" "exit $rc — see the Cronicle job log"
}
trap on_exit EXIT

# --------------------------------------------------------------------------
# 0. The author's credentials — before any work, so a missing key is a loud
#    failure at 04:45 and not four "session failed" lines
# --------------------------------------------------------------------------
# The hosted key is fetched only if a session will still use Model Studio.
HOSTED_NEEDED=0
[ "$AUTHOR" = qwen ] && [ "$NIGHT_SHADOW" != 1 ] \
  && { [ "$AUTHOR_PUBLIC" != local ] || [ "$AUTHOR_PRIVATE" != night ]; } && HOSTED_NEEDED=1
if [ "$HOSTED_NEEDED" = 1 ]; then
  command -v qwen >/dev/null || { log "qwen (Qwen Code) is not installed"; exit 1; }
fi
if [ "$AUTHOR_PUBLIC" = local ] && [ "$NIGHT_SHADOW" != 1 ]; then
  command -v opencode >/dev/null || { log "opencode is not installed (DIAGRAM_AUTHOR_PUBLIC=local)"; exit 1; }
fi
if [ "$HOSTED_NEEDED" = 1 ]; then
  [ -n "$QWEN_API_KEY" ] || QWEN_API_KEY=$(ssh -o BatchMode=yes coquille 'kp-get "Alibaba Cloud API Key"' 2>/dev/null || true)
  [ -n "$QWEN_API_KEY" ] || { log "no Model Studio API key (KeePass « Alibaba Cloud API Key »)"; exit 1; }
fi
# what the commits say about who wrote them — the truth, per backend
QWEN4_TRAILER="Qwen4-35B-A3B on bob (local) via OpenCode <noreply@alibabacloud.com>"
if [ "$AUTHOR_PRIVATE" = night ]; then
  command -v opencode >/dev/null || { log "opencode is not installed (DIAGRAM_AUTHOR_PRIVATE=night)"; exit 1; }
  [ -x "$NIGHT_DIR/session.sh" ] || { log "no local harness at $NIGHT_DIR"; exit 1; }
fi
# THE LEASE ON BOB (2026-12-09). The model bench stops bob's Ollama to measure;
# a night started by hand in the evening ran into it (2026-12-07: the bench was
# disabled by hand for that night). Wait until Ollama answers, then hold the
# lease: `banc-ctl pause` refuses while it is valid, and the bench retries
# later. It expires on its own, so a killed night never blocks the bench for
# longer than NIGHT_LEASE_MIN. Failing to take it only costs that protection.
LEASE_BOB_CMD="${LEASE_BOB_CMD:-$NIGHT_DIR/bob-lease.sh}"
if { [ "$AUTHOR_PRIVATE" = night ] || [ "$AUTHOR_PUBLIC" = local ]; } && [ -x "$LEASE_BOB_CMD" ]; then
  "$LEASE_BOB_CMD" wait "${NIGHT_BOB_WAIT_MIN:-60}" "$LOCAL_BASE" \
    || log "bob's Ollama did not answer for ${NIGHT_BOB_WAIT_MIN:-60} min — the local sessions will say so"
  # only the letters this run does
  lease_calc=30
  if wants A; then lease_calc=$(( lease_calc + $(night_p1_min A) + ${NIGHT_P2_MIN:-10} + LOCAL_WALL_MIN )); fi
  if wants C; then lease_calc=$(( lease_calc + $(night_p1_min C) + ${NIGHT_P2_MIN:-10} + LOCAL_WALL_MIN )); fi
  if wants B || wants D; then lease_calc=$(( lease_calc + LOCAL_WALL_MIN )); fi
  lease_min="${NIGHT_LEASE_MIN:-$lease_calc}"
  if "$LEASE_BOB_CMD" take "$lease_min" "docs-and-drawings$SUFFIX:$$" 2>/dev/null; then
    LEASE_HOLDER="docs-and-drawings$SUFFIX:$$"
  else
    log "could not take the lease on bob — the bench could stop Ollama under this run"
  fi
fi
if [ "$AUTHOR" = qwen ] && [ "$AUTHOR_PUBLIC" = local ]; then
  # B/D's commit. A and C write their own when local; hosted, they use this too.
  TRAILER="Co-Authored-By: Qwen4-35B-A3B on bob (local) via OpenCode <noreply@alibabacloud.com>"
  [ "$AUTHOR_PRIVATE" != night ] && TRAILER="Co-Authored-By: $QWEN_MODEL_PRIVATE via Qwen Code <noreply@alibabacloud.com>
$TRAILER"
elif [ "$AUTHOR" = qwen ]; then
  TRAILER="Co-Authored-By: $QWEN_MODEL_PRIVATE via Qwen Code <noreply@alibabacloud.com>"
  [ "$QWEN_MODEL_PUBLIC" != "$QWEN_MODEL_PRIVATE" ] && TRAILER="$TRAILER
Co-Authored-By: $QWEN_MODEL_PUBLIC via Qwen Code <noreply@alibabacloud.com>"
else
  TRAILER="Co-Authored-By: Claude Opus 5 <noreply@anthropic.com>
Co-Authored-By: Claude Sonnet 5 <noreply@anthropic.com>"
fi

# --------------------------------------------------------------------------
# 1. What moved since last night?
# --------------------------------------------------------------------------
heads=""
for r in "${PRIVATE_REPOS[@]}"; do
  git -C "$GIT_BASE/$r" fetch -q origin
  ref=$(git -C "$GIT_BASE/$r" rev-parse -q --verify origin/master 2>/dev/null \
     || git -C "$GIT_BASE/$r" rev-parse origin/main)
  heads+="$r $ref"$'\n'
done
# The other repos the sessions read as evidence (pfsense-iac, ha-iac, the site...)
# are not part of "what moved", but they are cut from origin all the same: fetch
# them too, or a session reads whatever a person last pulled. A fetch that fails
# is said out loud and the last fetched state is used, never a silent stale read.
for r in $(view_repos); do
  case " ${PRIVATE_REPOS[*]} " in *" $r "*) continue ;; esac
  git -C "$GIT_BASE/$r" fetch -q origin 2>/dev/null \
    || log "WARNING: could not fetch $r; its view will be its last fetched origin"
done
for r in "${PUBLIC_REPOS[@]}"; do
  ref=$(git ls-remote -q "https://github.com/ludorl82/$r.git" HEAD | cut -f1)
  [ -n "$ref" ] || { log "cannot resolve $r HEAD"; exit 1; }
  heads+="$r $ref"$'\n'
done

prev=$(cat "$STATE" 2>/dev/null || true)
# $(cat) strips the trailing newline; strip it from heads too or the
# whole-run skip can never trigger
# Locally, A and C run every night: their rotation needs no new input, and
# costs nothing but bob's time. The drawings still wait for a change.
if [ "${heads%$'\n'}" = "$prev" ] \
   && { [ "$AUTHOR_PRIVATE" != night ] || ! { wants A || wants C; }; }; then
  log "no input changed since last run — skipping"
  all_letters up "no change"
  exit 0
fi
priv_changed=0; pub_changed=0
for r in "${PRIVATE_REPOS[@]}"; do
  grep -qF "$(grep "^$r " <<<"$heads")" <<<"$prev" || priv_changed=1
done
for r in "${PUBLIC_REPOS[@]}"; do
  grep -qF "$(grep "^$r " <<<"$heads")" <<<"$prev" || pub_changed=1
done
# first run: treat everything as changed
[ -z "$prev" ] && priv_changed=1 && pub_changed=1

# --------------------------------------------------------------------------
# 2. Private doc reconciliation (sessions A and C), gated on green drift
# --------------------------------------------------------------------------
# Reconcile one labo document against the repos, in its own session.
# Both callers share this because the risky parts are identical: the drift
# gate, the shared-checkout delta check, and the rule that the DRIVER
# commits exactly one named file — never the model, never a sweep.
#
#   reconcile_doc <label> <file> <prompt-file> <max-turns>
reconcile_doc() {
  local label="$1" file="$2" prompt="$3" turns="$4" wall="${5:-90m}"
  local gate
  gate=$(python3 - "$KUMA_STATUS" <<'PY'
import json, sys, time, urllib.request
from datetime import datetime, timezone
url = sys.argv[1]
# Kuma caches /api/status-page/heartbeat/* for 1 minute (cache("1 minutes") in
# status-page-router.js). Since 2026-08-09 this gate can run seconds after the
# drift checks push — they chain now instead of sitting 15 min apart — so a
# cached response would judge tonight on YESTERDAY's beats: still status 1,
# still under 26h, silently green on the one night a check went red. apicache
# keys on the full URL, so a varying param is enough to force a fresh read.
if url.startswith(("http://", "https://")):
    url += ("&" if "?" in url else "?") + "cb=%d" % time.time()
try:
    with urllib.request.urlopen(url, timeout=15) as r:
        d = json.load(r)
    beats = d.get("heartbeatList", {})
    assert beats, "no monitors"
    now = datetime.now(timezone.utc)
    for mid, hb in beats.items():
        last = hb[-1]
        assert last["status"] == 1, f"monitor {mid} down"
        t = datetime.strptime(last["time"][:19], "%Y-%m-%d %H:%M:%S")
        age = (now - t.replace(tzinfo=timezone.utc)).total_seconds()
        assert age < 26 * 3600, f"monitor {mid} stale ({int(age/3600)}h)"
    print("green")
except Exception as e:
    print(f"not-green: {e}")
PY
) || gate="not-green: gate script failed"
  if [ "$gate" != "green" ]; then
    log "drift gate: $gate — skipping $label"
    summary+=("$label: skipped ($gate)")
    return 0
  fi

  # A WORKTREE OF ITS OWN, NEVER THE SHARED CHECKOUT (2026-09-16).
  #
  # These sessions used to edit ~/git/ludorl82/labo directly — the checkout
  # a person works in. When a session died mid-edit its prose stayed there,
  # uncommitted, and every run after it "could not pull labo (working tree
  # dirty?)" and reconciled against a stale copy; worse, the delta check below
  # could no longer tell the session's edit from the leftover. It happened for
  # real that day: the 15:43 run was killed during C, and the next run warned
  # on both A and C until the leftover was committed by hand.
  #
  # So each session gets a VIEW: a scratch directory holding the other repos as
  # symlinks and labo as a detached worktree cut from the remote. The
  # session edits there, the driver commits and pushes from there, and the
  # view is thrown away. A death leaves a dirty view — never the shared tree —
  # and the next run rescues it as a patch before deleting it.
  #
  # fetch, never pull: nothing here writes to the shared checkout any more.
  git -C "$GIT_BASE/labo" fetch -q origin 2>/dev/null \
    || { summary+=("$label: FAILED to fetch labo"); fail=1; return 0; }
  sweep_views "$label" "$file"

  # Opus 5, pinned. Sessions A and C read four IaC repos and a long prose
  # document and have to decide which of the two is WRONG -- that judgment is
  # the whole product here, and it is the one place a capability drop would be
  # invisible: a confidently-wrong reconciliation reads exactly like a correct
  # one. Pinned rather than inherited so editing the console's settings.json
  # cannot quietly change what runs at 04:45.
  # What moved since THIS session last looked. Empty means a full pass, and
  # the reason is already in the log — see private_delta.
  local extra kind drc=0
  # `|| drc=$?` and not a bare call: `set -e` is on, and rc 3 is a verdict
  # ("nothing to do"), not a failure.
  extra=$(private_delta "$label" "$file") || drc=$?
  if [ "$drc" = 3 ] && [ "$AUTHOR_PRIVATE" = night ]; then
    # Locally, a quiet night is not wasted: no delta, so the session runs its
    # ROTATION alone (scripts/night/selection.py), and bob is free at 04:45.
    drc=0; extra=""
  fi
  if [ "$drc" = 3 ]; then
    # The base is NOT advanced: nothing moved, so it already points at the
    # right place, and leaving `full` untouched is what makes the periodic
    # full pass still arrive on its own schedule after a run of quiet nights.
    summary+=("$label: skipped (nothing moved since its last pass)")
    return 0
  fi
  [ "$drc" = 0 ] || { summary+=("$label: delta check failed (exit $drc)"); fail=1; return 0; }
  if [ -n "$extra" ]; then kind=delta; else kind=full; fi

  # CEILING FOR A FULL PASS (2026-10-21, widened 2026-11-19). A full pass is not
  # the same job as a delta night: a delta night uses 35-60 turns, a full pass
  # reads the whole document against four repos and needs more. It first showed
  # on 2026-10-21: A came back after 19 days held by the drift gate (encodeur
  # and eventreur unplugged), had three renames, a new host and four vmHosts to
  # fold in, and hit 160 turns at 38 edits in, before it could finish. The
  # doubled ceiling went to passes more than twice FULL_EVERY_DAYS old, which
  # left the WEEKLY pass at 160 -- and on 2026-11-17, -18 and -19 it did not
  # fit. A read current-state.md in 27 slices and ran 103 greps, edited
  # nothing, hit 160 and banked nothing, so the same full pass came back at the
  # same ceiling the next night: red for three nights at $0.40 each, and it
  # would have gone on until the pass turned 14 days old.
  # So every full pass of a session that already has a recorded one gets twice
  # the turns and twice the wall clock; delta nights keep the ceiling, which is
  # there to stop a model that loops, not to ration one that has work.
  # The wall clock is only a backstop: at ~9 s a turn, 320 turns is ~48 min,
  # well inside Cronicle's 2 h limit on the event, so the turn ceiling binds.
  # A first-ever pass (no recorded full pass) keeps the ceiling, as before.
  # NOT UNDER `night` (2026-12-10): there a full pass is just a rotation night,
  # its length is the time budget (night_p1_min), and turns are not counted at
  # all -- the doubling changed nothing and logged "catching up 2d -- ceiling
  # raised to 320 turns" on ordinary nights, a sentence that sends the reader
  # looking for a problem that is not there.
  if [ "$kind" = full ] && [ "$AUTHOR_PRIVATE" != night ]; then
    local full_at
    full_at=$(awk '$1=="full"{print $2}' <<<"$(session_base "$label")")
    if [ -n "$full_at" ]; then
      turns=$(( turns * 2 ))
      case "$wall" in *m) wall="$(( ${wall%m} * 2 ))m" ;; esac
      log "$label: catching up $(( ( $(date +%s) - full_at ) / 86400 ))d — ceiling raised to $turns turns, $wall"
    fi
  fi

  local view wt shared_before shared_after delta rc=0
  mkdir -p "$VIEWS_DIR"
  view=$(mktemp -d "$VIEWS_DIR/$label.XXXXXX")
  wt="$view/labo"
  # Never the doc repo itself, its old name (a transition symlink) or another
  # session's worktree of it: they hold memoire/, Ludo's personal memory.
  #
  # Every other repo is cut from ORIGIN's tip, as fetched tonight, not linked to
  # the shared checkout. Until 2026-11-20 the view was a symlink to whatever a
  # person last pulled there: on 2026-11-20 pfsense-iac was 13 commits behind,
  # k3s-iac 39, and session A "corrected" robin and aria out of current-state.md
  # because the stale copy had never heard of them -- while its prompt said "checked
  # out at origin HEAD". The symlinks also exposed every unmerged worktree beside
  # the repos (nixos-iac-aria, k3s-iac-banc-*), which the sessions did read.
  # A detached worktree keeps `git log` / `git show` working, and moves nothing in
  # the shared checkout (drop_view removes it).
  local r rref
  for r in $(view_repos); do
    if rref=$(origin_ref "$r") \
       && git -C "$GIT_BASE/$r" worktree add -q --detach "$view/$r" "$rref" 2>/dev/null; then
      continue
    fi
    case " ${PRIVATE_REPOS[*]} " in
      *" $r "*) drop_view "$view"; summary+=("$label: FAILED to cut $r from origin"); fail=1; return 0 ;;
      *) log "$label: could not cut $r from origin, left out of the view" ;;
    esac
  done
  # Sparse: memoire/ (Ludo's personal memory, read only through labo-mcp) is not
  # checked out for the author model. The object store still holds it; the
  # prompts and the command allowlist keep the session on its files.
  { git -C "$GIT_BASE/labo" worktree add -q --no-checkout --detach "$wt" "$(netcfgs_ref)" \
      && git -C "$wt" sparse-checkout set --no-cone '/*' '!/memoire/' \
      && git -C "$wt" checkout -q --detach "$(netcfgs_ref)"; } 2>/dev/null \
    || { rm -rf "$view"; summary+=("$label: FAILED to create its labo worktree"); fail=1; return 0; }

  # A belt for the one way a session could still reach the shared checkout:
  # an absolute path. The prompts no longer name one, but a model that `cd`s
  # to ~/git/ludorl82 on its own would edit a person's working tree unseen.
  shared_before=$(git -C "$GIT_BASE/labo" status --porcelain)

  local task retried="" night_out="" night_turn=0
  if [ "$AUTHOR_PRIVATE" = night ]; then
    local mots; mots=$(mktemp)
    # The delta is computed on EVERY night, full or not: until 2026-12-10 it
    # was only on `delta` nights, and since the document changes almost daily
    # (Opus's fixes, the generated tables) most nights were `full` and judged
    # the rotation alone — a change to bob or pfSense waited for its turn.
    night_words "$label" "$mots" "$file"
    night_out=$(NIGHT_P1_MIN="$(night_p1_min "$label")" \
      "$NIGHT_DIR/session.sh" "$label" "$view" "$file" "$mots" "$STATE_DIR/night" | tail -1) || rc=$?
    rm -f "$mots"
    log "$label: $night_out"
    case "$rc" in
      0) night_turn=$(grep -o 'round=[01]' <<<"$night_out" | cut -d= -f2) ;;
      4) drop_view "$view"
         summary+=("$label: skipped — bob or qwen4 unreachable (no hosted fallback, by design)"); fail=1; return 0 ;;
    esac
  else
  task="$(cat "$GIT_BASE/nixos-iac/scripts/prompts/$prompt")$extra"
  run_author "$label" "$view" "$task" "$turns" "$wall" \
      "git log" "git diff" "git show" "git status" || rc=$?
  # ONE MORE TRY AFTER A CONTENT-FILTER REFUSAL (2026-09-17).
  #
  # C was refused three times in two days (exit 60), and none of the refused
  # requests was refused again when replayed — 17 replays, same model, same
  # envelope. Whatever the filter reacts to, it is not a fixed word in a fixed
  # file, so a second session has a real chance where a second night would
  # just lose a day. Safe because a refusal banks nothing: the base did not
  # move, so the retry reviews exactly the same window. Its partial edit is
  # saved as a patch, then the worktree is reset so the retry starts from the
  # document as it is on the remote, not from half of an abandoned edit.
  # Once only: two refusals in a row fail the session as before.
  if [ "$rc" = 60 ]; then
    rescue_worktree "$wt" "refused-$label" "$file"
    git -C "$wt" reset -q --hard
    git -C "$wt" clean -fdq
    log "$label: refused by the API — one more try from a clean worktree"
    rc=0; retried=", after one API refusal"
    run_author "$label" "$view" "$task" "$turns" "$wall" \
        "git log" "git diff" "git show" "git status" || rc=$?
  fi
  fi
  # LOCAL: a full pass is banked only when the rotation went all the way round
  # (a night judges ~a fifth of the document); until then the night is a delta,
  # and the full-pass clock keeps asking for the rest.
  if [ "$AUTHOR_PRIVATE" = night ] && [ "$kind" = full ] && [ "$night_turn" != 1 ]; then kind=delta; fi
  if [ "$rc" != 0 ]; then
    # A failed session's partial edit is not thrown away with the view: it is
    # saved as a patch first, the same way a refused drawing is.
    rescue_worktree "$wt" "session-failed-$label" "$file"
    drop_view "$view"
    summary+=("$label: $AUTHOR session failed (exit $rc)${RESCUED:+ — partial edit saved: $RESCUED}"); fail=1; return 0
  fi

  shared_after=$(git -C "$GIT_BASE/labo" status --porcelain)
  if [ "$shared_before" != "$shared_after" ]; then
    log "$label: the SHARED labo checkout changed during the session — not touching it, a person should look"
    summary+=("$label: WARNING the shared labo checkout changed while it ran")
  fi

  # -uall: a new file shows as itself, not as its new folder (nuit/ is new)
  delta=$(git -C "$wt" status --porcelain -uall | awk '{print $2}' || true)
  if [ -z "$delta" ]; then
    drop_view "$view"
    [ -n "$night_out" ] && summary+=("$label: ${night_out#night: }")
    # The base advances ONLY here and after a successful push. A session that
    # hit its turn ceiling, touched the wrong file or failed to push never saw
    # the whole window, and moving its base would swallow those commits for
    # good — the next run would call them "already reviewed" without anyone
    # having reviewed them.
    remember_pass "$label" "$file" "$kind"
    summary+=("$label: already matched the repos ($kind$retried)")
    return 0
  fi
  local allowed="$file"
  [ "$AUTHOR_PRIVATE" = night ] && allowed="$file
$NIGHT_UNCERTAIN_FILE"
  if grep -vxF -f <(printf '%s\n' "$allowed") <<<"$delta" | grep -q .; then
    log "$label touched unexpected files: $delta — NOT committing"
    # shellcheck disable=SC2086  # one argument per path, on purpose
    rescue_worktree "$wt" "stray-$label" $delta
    drop_view "$view"
    summary+=("$label: FAILED (unexpected files: $delta)"); fail=1
    return 0
  fi
  # by name, never a sweep — and only the files the gate above allowed
  local f; for f in $delta; do git -C "$wt" add -- "$f"; done
  local msg="$file: nightly reconcile against the IaC repos

Automated (docs-and-drawings, drift checks green tonight).

$TRAILER"
  if [ "$AUTHOR_PRIVATE" = night ]; then
    msg="$file: nightly reconcile (local qwen4)

Automated (docs-and-drawings, guided local session, scripts/night/).
Only simple facts proven by an excerpt of the repos are written here;
the rest is in $NIGHT_UNCERTAIN_FILE, for Opus's weekly pass.
${night_out#night: }

Co-Authored-By: $QWEN4_TRAILER"
  fi
  git -C "$wt" commit -q -m "$msg"
  local branch; branch=$(netcfgs_ref); branch="${branch#origin/}"
  local pushed=0
  if [ "$NIGHT_SHADOW" = 1 ]; then
    git -C "$wt" push -q --force origin "HEAD:refs/heads/night-shadow-$label" 2>/dev/null && pushed=1
  else
    push_rebase "$wt" origin HEAD "$branch" && pushed=1
  fi
  if [ "$pushed" != 1 ]; then
    # The commit exists only in a view about to be deleted, so keep it.
    mkdir -p "$RESCUE_DIR"
    git -C "$wt" format-patch -q -1 -o "$RESCUE_DIR" 2>/dev/null || true
    drop_view "$view"
    summary+=("$label: FAILED to push $file (commit saved in $RESCUE_DIR)"); fail=1; return 0
  fi
  local sha; sha=$(git -C "$wt" rev-parse --short HEAD)
  drop_view "$view"
  remember_pass "$label" "$file" "$kind"
  summary+=("$label: $file reconciled ($sha, $kind$retried)${night_out:+ — ${night_out#night: }}")
}

# --------------------------------------------------------------------------
# 2a. Generated tables — no model (2026-12-09)
# --------------------------------------------------------------------------
# current-state.md's fact tables (VLAN 10 hosts, BMCs, LAN reservations, k3s nodes, Cronicle events, and since 2026-12-12 the Physical layout device lists) are BLOCKS GENERATED from their sources
# (scripts/night/tables.py: pfSense DNS, labo.dualHomed, fleet.json,
# nixos-version read live through labo-lire). Rewritten before A, so A reads
# the night's facts; affirmations.py skips the blocks, so nobody judges them. One
# named file committed, like A; a cell it cannot establish keeps its value.
run_tables() {
  local ref wt src out rc=0
  ref=$(netcfgs_ref)
  git -C "$GIT_BASE/labo" fetch -q origin 2>/dev/null \
    || { summary+=("tables: FAILED to fetch labo"); fail=1; return 0; }
  src=$(mktemp -d /tmp/diagram-tables.XXXXXX); wt="$src/labo"
  git -C "$GIT_BASE/labo" worktree add -q --detach "$wt" "$ref" 2>/dev/null \
    || { rm -rf "$src"; summary+=("tables: FAILED to create its labo worktree"); fail=1; return 0; }
  if ! { git -C "$GIT_BASE/pfsense-iac" show "$(origin_ref pfsense-iac)":data/dns.yaml > "$src/dns.yaml" \
      && git -C "$GIT_BASE/pfsense-iac" show "$(origin_ref pfsense-iac)":data/dhcp.yaml > "$src/dhcp.yaml" \
      && mkdir -p "$src/nixos" \
      && git -C "$GIT_BASE/nixos-iac" archive "$(origin_ref nixos-iac)" flake.nix hosts | tar -x -C "$src/nixos"; } 2>/dev/null; then
    git -C "$GIT_BASE/labo" worktree remove --force "$wt" 2>/dev/null; rm -rf "$src"
    summary+=("tables: FAILED to read its sources (pfsense-iac, nixos-iac)"); fail=1; return 0
  fi
  # the pin is optional: without it the inline k3s value keeps what it says
  git -C "$GIT_BASE/nixos-iac" show "$(origin_ref nixos-iac)":pins.nix > "$src/nixos/pins.nix" 2>/dev/null \
    || rm -f "$src/nixos/pins.nix"
  # the Cronicle events are optional too (k3s-iac cronicle/evenements, since
  # 2026-12-11): without them the auto:cronicle table keeps what it says
  local cron=()
  if git -C "$GIT_BASE/k3s-iac" archive "$(origin_ref k3s-iac)" cronicle/evenements 2>/dev/null \
      | tar -x -C "$src" 2>/dev/null && [ -d "$src/cronicle/evenements" ]; then
    cron=(--cronicle "$src/cronicle/evenements")
  fi
  out=$(python3 -I "$NIGHT_DIR/tables.py" --doc "$wt/current-state.md" --dns "$src/dns.yaml" \
        --dhcp "$src/dhcp.yaml" --nixos "$src/nixos" --fleet "$wt/fleet.json" --pins "$src/nixos/pins.nix" \
        --os-cmd "${NIGHT_OS_CMD:-labo-lire}" --k8s-cmd "${NIGHT_K8S_CMD:-kubectl}" "${cron[@]}" \
        --placement "$VM_PLACEMENT" --write 2>&1 | tail -1) || rc=$?
  if [ "$rc" != 0 ]; then
    summary+=("tables: FAILED ($out)"); fail=1
  elif [ -n "$(git -C "$wt" status --porcelain -- current-state.md)" ] && [ "$NIGHT_SHADOW" != 1 ]; then
    git -C "$wt" add -- current-state.md
    git -C "$wt" commit -q -m "current-state.md: tables regenerated

Automated, no model (docs-and-drawings, scripts/night/tables.py).
$out"
    local branch="${ref#origin/}"
    if push_rebase "$wt" origin HEAD "$branch"; then
      summary+=("$out, $(git -C "$wt" rev-parse --short HEAD)")
    else
      mkdir -p "$RESCUE_DIR"; git -C "$wt" format-patch -q -1 -o "$RESCUE_DIR" 2>/dev/null || true
      summary+=("tables: FAILED to push (commit saved in $RESCUE_DIR)"); fail=1
    fi
  else
    summary+=("$out")
  fi
  git -C "$GIT_BASE/labo" worktree remove --force "$wt" 2>/dev/null; rm -rf "$src"
  return 0
}

# --------------------------------------------------------------------------
# 2a0. Where the VMs are tonight — no model (2026-12-13)
# --------------------------------------------------------------------------
# The VMs move between the four X11SRA (vm-move, host shutdown evacuation), so
# fleet.json stopped saying where they run: a movable VM is `movable: true`
# and has no `hostedBy`. scripts/night/placement.py asks each labo.vmHost
# `virsh list --all` (labo-lire) and keeps the answer in $VM_PLACEMENT, which
# the tables read tonight and the fleet seed reads at D (the public copy gets
# the measured `hostedBy`, so the rack drawing still nests the VM). Its
# problems (a VM defined nowhere or twice, a pinned VM off its host) go to the
# hardware monitor with run_hardware's: both say whether fleet.json and the
# machines agree.
VM_PLACEMENT="$STATE_DIR/vm-placement.json"
PLACEMENT_PROBLEMS=""
run_placement() {
  local out rc=0 nix
  nix=$(mktemp -d /tmp/diagram-placement.XXXXXX)
  if ! { git -C "$GIT_BASE/labo" show "$(netcfgs_ref):fleet.json" > "$nix/fleet.json" \
       && git -C "$GIT_BASE/nixos-iac" archive "$(origin_ref nixos-iac)" hosts | tar -x -C "$nix"; } 2>/dev/null; then
    rm -rf "$nix"; summary+=("placement: not measured (could not read fleet.json or nixos-iac hosts/)"); return 0
  fi
  mkdir -p "$STATE_DIR"
  out=$(python3 -I "$NIGHT_DIR/placement.py" --fleet "$nix/fleet.json" --nixos "$nix" \
        --out "$VM_PLACEMENT" --read-cmd "${NIGHT_OS_CMD:-labo-lire}" 2>&1) || rc=$?
  rm -rf "$nix"
  log "$out"
  summary+=("$(head -1 <<<"$out")")
  [ "$rc" = 1 ] && PLACEMENT_PROBLEMS=$(tail -n +2 <<<"$out" | sed 's/^  - //' | paste -sd ';' | sed 's/;/; /g')
  return 0
}

# --------------------------------------------------------------------------
# 2a'. The machines' say on fleet.json — no model (2026-12-12)
# --------------------------------------------------------------------------
# scripts/night/hardware.py asks each physical NixOS host (labo-lire: uname,
# /sys, /proc, lscpu, lsblk, read-only) what it is, and compares with
# labo/fleet.json: the board against `model`, the architecture against `spec`,
# processor, memory and disks against the private `hardware` object. It NEVER
# writes fleet.json (labo backlog, « Inventaire matériel vérifié »): what
# disagrees or was never declared comes out as a proposal, a copy of
# fleet.json with the measured values in, for a person to read and commit. A
# host that does not answer is unverified, not a failure.
#
# Its own Kuma monitor (the push URL in ~/.config/kuma-hardware-push, none
# until it exists), and NOT the night's `fail`: a disk swapped in a server
# says nothing about whether A did its job. report_per_letter() therefore
# never reads its line as a failure: it belongs to no letter, and a shared
# failing line puts EVERY letter down.
HARDWARE_PROPOSAL="$STATE_DIR/hardware-proposal.json"
run_hardware() {
  local ref src out rc=0 url
  url="${KUMA_PUSH_URL_HARDWARE:-$(cat "$HOME/.config/kuma-hardware-push" 2>/dev/null || true)}"
  ref=$(netcfgs_ref)
  src=$(mktemp -d /tmp/diagram-hardware.XXXXXX)
  rm -f "$HARDWARE_PROPOSAL"
  if ! git -C "$GIT_BASE/labo" show "$ref:fleet.json" > "$src/fleet.json" 2>/dev/null; then
    out="hardware: not checked (could not read fleet.json from $ref)"; rc=2
  else
    out=$(python3 -I "$NIGHT_DIR/hardware.py" --fleet "$src/fleet.json" \
          --read-cmd "${NIGHT_OS_CMD:-labo-lire}" --propose "$HARDWARE_PROPOSAL" 2>&1) || rc=$?
    log "$out"
    [ "$rc" -le 1 ] || out="hardware: not checked ($(tail -1 <<<"$out"))"
  fi
  rm -rf "$src"
  summary+=("$(head -1 <<<"$out")")
  if [ -n "$url" ]; then
    # the VM placement's problems share this monitor (run_placement)
    if [ "$rc" = 0 ] && [ -z "$PLACEMENT_PROBLEMS" ]; then kuma up "$(head -1 <<<"$out")" "$url"
    elif [ "$rc" = 0 ]; then kuma down "VMs: $PLACEMENT_PROBLEMS" "$url"
    else kuma down "$(head -1 <<<"$out")${PLACEMENT_PROBLEMS:+; VMs: $PLACEMENT_PROBLEMS}" "$url"; fi
  fi
  return 0
}

# --------------------------------------------------------------------------
# 2b. The fleet seed — its own session on purpose. It used to be a second
#     deliverable of session A, which starved on turns and lost BOTH jobs
#     (2026-08-08). One deliverable per session is also what makes the
#     delta checks meaningful.
# --------------------------------------------------------------------------
run_fleet_seed() {
  # DETERMINISTIC since 2026-08-19. This used to open a headless Claude session
  # that read labo/physical-layout.md (prose) and wrote FLEET_OUT (JSON).
  # The driver's own comment called it "a structured transform, two gates
  # after" — the category that needs no judgement — and it earned that the hard
  # way: four distinct failures in one day, and eight days of shipping nothing
  # while the job reported GREEN.
  #
  # The data is durable state now, in labo/fleet.json. This step validates
  # and copies, and — third argument — cross-checks the DECLARED half against
  # nixos-iac/hosts/ through the shared host map: add or retire a host without
  # telling fleet.json and the emit is refused. That closes the gap session C
  # found when it refuted an earlier claim in this comment that C reconciled
  # the file (it has one deliverable and may not touch another). The UNDECLARED
  # half — switches, UPSes, the printer — has no source of truth and is still a
  # human's job. Both gates below
  # are unchanged: fleet_denylist_clean and scan-public.py still decide whether
  # it may be published, and the missing-deliverable check still fails loudly.
  #
  # No scratch dir, no sandbox, no tool allowlist, no turn budget, no repo
  # snapshot — a script cannot wander into a working tree, so the guard that
  # existed to catch that is gone with the thing it guarded.
  rm -f "$FLEET_OUT"
  # This driver logs through log() to stdout, which Cronicle captures; it has
  # no LOGFILE (that is weekly-updates.sh's convention, and borrowing it here
  # cost a run on 2026-08-19: `LOGFILE: unbound variable` under `set -u`).
  # From the REMOTE (fleet.json alone since 2026-12-12: the Physical layout
  # section is generated from it, so emit-fleet no longer reads the prose).
  # The reconcile sessions no longer pull the shared checkout,
  # so reading the file straight from it could publish a copy a person never
  # pushed — or one days stale.
  local seed_src ref
  seed_src=$(mktemp -d)
  git -C "$GIT_BASE/labo" fetch -q origin 2>/dev/null || true
  ref=$(netcfgs_ref)
  if ! git -C "$GIT_BASE/labo" show "$ref:fleet.json" > "$seed_src/fleet.json" 2>/dev/null; then
    rm -rf "$seed_src"
    summary+=("seed: FAILED (could not read fleet.json from $ref)"); fail=1; return 0
  fi
  # The other side of the cross-check comes from the remote too. Reading
  # hosts/ from the shared checkout compared a fresh fleet.json with a stale
  # host list: on 2026-11-01 the checkout was 11 commits behind, missed
  # hosts/aria (#290) and the emit was refused for a host that IS declared.
  # Same for emit-fleet.py itself — run the copy from origin, not the checkout.
  local iac_ref
  git -C "$GIT_BASE/nixos-iac" fetch -q origin 2>/dev/null || true
  iac_ref=$(git -C "$GIT_BASE/nixos-iac" rev-parse -q --verify origin/master)
  mkdir -p "$seed_src/nixos-iac"
  if ! git -C "$GIT_BASE/nixos-iac" archive "$iac_ref" hosts scripts 2>/dev/null \
       | tar -x -C "$seed_src/nixos-iac"; then
    rm -rf "$seed_src"
    summary+=("seed: FAILED (could not export nixos-iac hosts/ from origin)"); fail=1; return 0
  fi
  # the movable VMs are placed where A's run found them (run_placement)
  local placed=()
  [ -s "$VM_PLACEMENT" ] && placed=(--placement "$VM_PLACEMENT")
  if ! emit_out=$(python3 "$seed_src/nixos-iac/scripts/emit-fleet.py" "${placed[@]}" \
        "$seed_src/fleet.json" "$FLEET_OUT" "$seed_src/nixos-iac" 2>&1); then
    rm -rf "$seed_src"
    log "seed: emit-fleet refused the source: $emit_out"
    summary+=("seed: FAILED (emit-fleet refused labo/fleet.json)"); fail=1; return 0
  fi
  rm -rf "$seed_src"
  if [ ! -s "$FLEET_OUT" ]; then
    log "seed: emit-fleet exited 0 but wrote nothing — treating as FAILURE"
    summary+=("seed: FAILED — no fleet.json written"); fail=1; return 0
  fi
  log "seed: $emit_out"
  summary+=("seed: emitted from labo/fleet.json")
}

# --------------------------------------------------------------------------
# 3a. Session E — the dispatch: one line about what moved in the fleet
# --------------------------------------------------------------------------
# 3. Session B — public architectural component, in a public-only scratch
# --------------------------------------------------------------------------
# The published fleet.json, as origin/dev has it. A blob-less shallow clone:
# one commit, one blob, whatever else the site carries.
fetch_published_seed() {
  local t
  mkdir -p "$STATE_DIR"; rm -f "$SEED_PUBLISHED"
  t=$(mktemp -d /tmp/diagram-seed.XXXXXX)
  if git clone -q --depth 1 --branch dev --no-checkout --filter=blob:none \
       "$SITE_REMOTE" "$t/site" 2>/dev/null \
     && git -C "$t/site" show HEAD:src/data/fleet.json > "$SEED_PUBLISHED.tmp" 2>/dev/null; then
    mv "$SEED_PUBLISHED.tmp" "$SEED_PUBLISHED"
  else
    rm -f "$SEED_PUBLISHED.tmp"
    log "published seed: could not read fleet.json at origin/dev — treated as changed"
  fi
  rm -rf "$t"
}

# MAY SESSION B SIT THIS NIGHT OUT? (2026-12-10)
#
# diagram-delta.py says B is never skipped, and why: on 2026-08-08 it fixed a
# false sentence from what it read in the snapshots, a fact the topology does
# not carry. That case is why this is not a skip on an empty delta alone. B
# sits out only when ALL of these hold, and the last one is the net that
# catches the 08-08 kind:
#   - the joined topology is identical to the committed one (generated and
#     sources aside: the stamp and the snapshot SHAs move every time);
#   - the structural delta for B is empty and D is skipped too;
#   - B's prompt is the one its last real session read;
#   - that session ended well less than B_MAX_SKIP_DAYS ago.
# $1 = scratch dir. Prints the reason it may NOT skip, or nothing.
b_skip_refusal() {
  local scratch="$1" seen="$STATE_DIR/seen-B" at sha now
  [ "${B_MAY_SKIP:-1}" = 1 ] || { echo "skipping disabled"; return; }
  [ "$2" = 0 ] || { echo "D runs"; return; }
  [ -s "$scratch/delta-B.json" ] && python3 -c \
    "import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get('empty') else 1)" \
    "$scratch/delta-B.json" || { echo "structural delta not empty"; return; }
  python3 - "$scratch/architecture.prev.json" "$scratch/architecture.json" <<'PYARCH' \
    || { echo "topology moved"; return; }
import json, sys
def core(p):
    with open(p) as f:
        d = json.load(f)
    return {k: v for k, v in d.items() if k not in ("generated", "sources")}
try:
    sys.exit(0 if core(sys.argv[1]) == core(sys.argv[2]) else 1)
except Exception:
    sys.exit(1)
PYARCH
  [ -s "$seen" ] || { echo "no record of a last session"; return; }
  at=$(awk '$1=="at"{print $2}' "$seen"); sha=$(awk '$1=="prompt"{print $2}' "$seen")
  [ "$sha" = "$(b_prompt_sha "$scratch")" ] || { echo "prompt changed"; return; }
  now=$(date +%s)
  [ -n "$at" ] && [ $(( now - at )) -lt $(( B_MAX_SKIP_DAYS * 86400 )) ] \
    || { echo "last session over ${B_MAX_SKIP_DAYS}d ago"; return; }
}
b_prompt_sha() { sha256sum < "$1/site/scripts/topology/prompts/arch-diagram.md" | cut -c1-16; }
# written only once B's work is safely home (pushed, or nothing to push)
b_seen() {
  [ "$1" = 1 ] || return 0
  mkdir -p "$STATE_DIR"
  printf 'at %s\nprompt %s\n' "$(date +%s)" "$(b_prompt_sha "$2")" > "$STATE_DIR/seen-B"
}

run_session_b() {
  local scratch
  scratch=$(mktemp -d /tmp/diagram-sync.XXXXXX)
  # clears itself: run_session_b is called through run_step, whose own return
  # would fire it again with $scratch out of scope (set -u)
  trap 'rm -rf "$scratch"; trap - RETURN' RETURN
  mkdir -p "$scratch/snapshots"
  local r
  for r in "${PUBLIC_REPOS[@]}"; do
    git clone -q --depth 1 "https://github.com/ludorl82/$r.git" "$scratch/snapshots/$r"
  done
  git clone -q --branch dev "git@github.com:ludorl82/labodeludo.dev.git" "$scratch/site"
  # Yesterday's topology, before the join overwrites it. This is what makes
  # the dispatch possible at all: the committed copy IS the previous state,
  # so nothing extra has to be stored between runs.
  git -C "$scratch/site" show HEAD:src/data/architecture.json \
    > "$scratch/architecture.prev.json" 2>/dev/null || true

  python3 "$scratch/site/scripts/topology/join-topology.py" \
    "$scratch/snapshots" "$scratch/site/src/data/architecture.json"
  cp "$scratch/site/src/data/architecture.json" "$scratch/architecture.json"

  # The fleet seed crosses from private to public HERE, and only here: the
  # session that read the real names wrote a candidate, two independent
  # gates judged it, and this deterministic step — not the model — carries
  # it over. Same shape as sanitize-public.sh's publish rule.
  # (D's work: a run without D leaves the published seed alone)
  if [ "$RUN_D" = 1 ] && [ -s "$FLEET_OUT" ]; then
    if python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$FLEET_OUT" \
       && fleet_denylist_clean "$FLEET_OUT" \
       && python3 "$scratch/site/scripts/topology/scan-public.py" "$FLEET_OUT"; then
      python3 - "$FLEET_OUT" "$scratch/site/src/data/fleet.json" "$(date -u +%FT%TZ)" <<'PYSEED'
import json, os, sys
d = json.load(open(sys.argv[1]))
d["generated"] = sys.argv[3]          # the session cannot know the time
# NO EMPTY COMMIT (2026-12-09): from 11-28 on, the site took one commit a
# night whose only change was this stamp. When nothing else moved, the
# published stamp stays — it now dates the last change of the data.
try:
    old = json.load(open(sys.argv[2])) if os.path.exists(sys.argv[2]) else {}
except ValueError:
    old = {}
if old.get("generated") and {k: v for k, v in old.items() if k != "generated"} \
        == {k: v for k, v in d.items() if k != "generated"}:
    d["generated"] = old["generated"]
json.dump(d, open(sys.argv[2], "w"), indent=2, sort_keys=True, ensure_ascii=False)
open(sys.argv[2], "a").write("\n")
PYSEED
      cp "$scratch/site/src/data/fleet.json" "$scratch/fleet.json"
      fleet_published=1
      summary+=("seed: fleet.json passed both gates")
    else
      summary+=("seed: fleet.json REFUSED by a gate — not published")
      fail=1
    fi
  fi

  # What moved in the STRUCTURE since each drawing was last made, computed
  # rather than left for the session to discover (diagram-delta.py). For B it
  # is a hint and nothing more: replayed against the seven real redraws, it
  # came back empty on three, and one of those corrected a false sentence the
  # session found in the snapshots, which the data does not carry. For D it
  # can also say "skip": the racks read fleet.json alone, so identical devices,
  # racks and prompt leave a session nothing to learn.
  local c run_d="$RUN_D"
  for c in B D; do
    python3 "$scratch/site/scripts/topology/diagram-delta.py" --site "$scratch/site" \
        --component "$c" --out "$scratch/delta-$c.json" >/dev/null 2>&1 \
      || { log "$c: diagram-delta could not tell — the session runs without it"
           rm -f "$scratch/delta-$c.json"; }
  done
  if [ -s "$scratch/delta-D.json" ] && python3 -c \
       "import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get('skip') else 1)" \
       "$scratch/delta-D.json"; then
    run_d=0
  fi

  # Two public authors, one deliverable each, sharing this clone and the
  # single build below. B draws the architecture from the topology; D draws
  # the racks from the fleet seed.
  # B on Opus 5: deciding what an architecture drawing should SHOW -- what to
  # group, what to leave out, what goes in the middle -- is the judgment the
  # deterministic renderer could not supply, which is the reason this session
  # exists at all. D on Sonnet 5: the rack elevation is data-driven by
  # contract (the guard below refuses it if it stops reading fleet.json), so
  # there is far less to decide and a wrong stacking order is visible.
  # B works from the scratch root (the prompt names site/ and snapshots/), so
  # its build command carries --prefix; D works inside site/.
  local b_ok=0 b_why=""
  if [ "$RUN_B" = 1 ]; then b_why=$(b_skip_refusal "$scratch" "$run_d"); fi
  if [ "$RUN_B" != 1 ]; then
    :   # not B's run
  elif [ -z "$b_why" ]; then
    summary+=("B: topology unchanged since its last session — no session")
  else
  log "B runs: $b_why"
  run_author B "$scratch" "$(cat "$scratch/site/scripts/topology/prompts/arch-diagram.md")$(delta_section "$scratch/delta-B.json")

Exact build command, from the current directory: \`npm --prefix site run build\` (SHOW_LIVE_ARCH is already in the environment)." \
      60 60m "npm --prefix site run build" "git -C site diff" "git -C site status" "ls" \
    && b_ok=1 \
    || { summary+=("B: $AUTHOR session failed (exit $?)"); fail=1; }
  fi
  if [ "$run_d" = 1 ]; then
    run_author D "$scratch/site" "$(cat "$scratch/site/scripts/topology/prompts/rack-diagram.md")$(delta_section "$scratch/delta-D.json")" \
        100 60m "npm run build" "git diff" "git status" "ls" \
      || { summary+=("D: $AUTHOR session failed (exit $?)"); fail=1; }
  elif [ "$RUN_D" = 1 ]; then
    summary+=("D: fleet unchanged since the last rack drawing — no session")
  fi

  # Sessions E (dispatch) and F (suggested questions) ran here until
  # 2026-09-07. They moved to scripts/daily-bob-sync.sh, for cadence and for
  # the gate: neither draws anything, so riding along on a weekly redraw meant
  # a "dépêche de la nuit" rewritten once a week — and both sat behind THIS
  # function, which only runs when the public snapshots moved. A run on
  # 2026-09-07 proved the second half: `B: skipped (no public change)` and the
  # two of them never started, though the suggested questions have nothing
  # whatsoever to do with a snapshot. See that file's header.

  # A sandboxed session can create a scratch file and then be refused every
  # way of deleting it. Session D hit exactly that on 2026-08-08: it wrote
  # `.rack-layout-check.mjs` to verify its own layout, found `rm`, `unlink`,
  # `git clean` and `find -delete` all denied, and said so in its report —
  # and the stray-file guard then threw away BOTH redraws over one leftover.
  #
  # The driver is not sandboxed, and this clone is ephemeral: it is deleted
  # on return whatever happens. So untracked leftovers are ours to sweep,
  # and sweeping them costs nothing — every file that may legitimately be
  # committed here is already tracked, so none of them can be swept. What
  # remains after this is a modified TRACKED file, which is the thing the
  # guard actually exists to catch.
  local swept
  swept=$(git -C "$scratch/site" clean -nd 2>/dev/null \
    | sed 's/^Would remove //' | tr '\n' ' ' || true)
  if [ -n "${swept// /}" ]; then
    git -C "$scratch/site" clean -fdq
    log "swept session scratch files from the throwaway clone: $swept"
  fi

  # THE SEARCH INDEX IS NOT A SESSION'S WORK (2026-09-17).
  #
  # `public/bob-vectors.json` is tracked, 2.8 MB, and rebuilt by `npm run
  # build` — which session B and D are allowed to run. So the session hands the
  # guard a modified file it never meant to touch, and the guard did what it is
  # for: it refused BOTH drawings (2026-09-17, first build since the duo
  # articles shipped — the committed index was five days stale). It will do it
  # again every time an article lands.
  #
  # Whatever a session left in it is discarded here, before anything is judged.
  # The driver rebuilds the index itself further down and commits THAT: a
  # deterministic transform of published content, the same rule as fleet.json.
  git -C "$scratch/site" checkout -q -- public/bob-vectors.json 2>/dev/null || true

  # Nothing outside this set may have moved. The data files are the driver's
  # own byproducts; the two components are the sessions' one deliverable
  # each. Anything else means a session went somewhere it should not have.
  local ARCH="src/components/LiveArchDiagram.astro"
  local RACK="src/components/RackDiagram.astro"
  local changed stray
  changed=$(git -C "$scratch/site" status --porcelain | awk '{print $2}' \
    | grep -v -e '__pycache__' || true)
  stray=$(grep -v -e "^$ARCH$" -e "^$RACK$" -e '^src/data/architecture.json$' \
                 -e '^src/data/fleet.json$' <<<"$changed" || true)
  if [ -n "$stray" ]; then
    log "public sessions touched unexpected files: $stray — NOT committing"
    # the deliverables themselves may be perfectly good; do not let a guard
    # trip destroy them the way the push race did
    rescue_worktree "$scratch/site" stray-refusal "$ARCH" "$RACK"
    summary+=("$BD_LABEL: FAILED (unexpected files: $(tr '\n' ' ' <<<"$stray"))${RESCUED:+ — deliverables saved to $RESCUED}")
    fail=1; return 0
  fi

  # Gate each component that actually changed, then stage it.
  if grep -qx "$ARCH" <<<"$changed"; then
    python3 "$scratch/site/scripts/topology/scan-public.py" "$scratch/site/$ARCH" \
      || { summary+=("B: FAILED scan-public gate"); fail=1; return 0; }
    # the interactivity contract: a refresh must not strip the attributes
    # that make the drawing clickable
    # occurrences, not matching LINES: today the real component happens to
    # carry one per line, so grep -c agreed by luck. A redraw that packs two
    # onto a line would fail the gate for no reason.
    if [ "$(grep -o 'data-node' "$scratch/site/$ARCH" | wc -l)" -lt 10 ]; then
      summary+=("B: FAILED interactivity contract (data-node attributes stripped)")
      fail=1; return 0
    fi
    git -C "$scratch/site" add "$ARCH"
    summary+=("B: architecture redrawn")
  elif [ "$b_ok" = 1 ]; then
    summary+=("B: architecture already matched the topology")
  fi

  if grep -qx "$RACK" <<<"$changed"; then
    python3 "$scratch/site/scripts/topology/scan-public.py" "$scratch/site/$RACK" \
      || { summary+=("D: FAILED scan-public gate"); fail=1; return 0; }
    # the racks must stay data-driven: the hand-kept SVG this replaced
    # drifted precisely because names were typed into it
    if ! grep -q 'fleet.devices\|fleet\.json' "$scratch/site/$RACK"; then
      summary+=("D: FAILED (rack drawing no longer reads the fleet data)")
      fail=1; return 0
    fi
    git -C "$scratch/site" add "$RACK"
    summary+=("D: racks redrawn")
  elif [ "$run_d" = 1 ]; then
    summary+=("D: racks already matched the fleet")
  fi

  # one build for whatever is staged (diagram, racks, seed, any combination)
  # by here both components have passed scan-public, so rescuing them stores
  # nothing that was not already cleared to be public
  ( cd "$scratch/site" && npm ci --silent && SHOW_LIVE_ARCH=1 npm run build >/dev/null ) \
    || { rescue_worktree "$scratch/site" build-failure "$ARCH" "$RACK"
         summary+=("$BD_LABEL: FAILED build${RESCUED:+ — deliverables saved to $RESCUED}")
         fail=1; return 0; }

  # The rules the prompts STATE and nothing used to check — canvas width,
  # overlapping boxes, counts typed by hand, colours outside the theme, a
  # French aria-label, the author's reasoning left in the file, a rewrite
  # passed off as an edit. A hosted model kept them on its own; the lab's
  # model is why they are a program now. Runs on the build just made, against
  # HEAD, so it judges only what tonight's session changed.
  #
  # Fail closed: a clone without the checker is a site this driver does not
  # know how to judge, not a site with nothing to judge.
  local lint_file lint_out
  for c in B D; do
    [ "$c" = B ] && lint_file="$ARCH" || lint_file="$RACK"
    grep -qx "$lint_file" <<<"$changed" || continue
    if [ ! -f "$scratch/site/scripts/check-diagram-lint.mjs" ] \
       || ! lint_out=$(cd "$scratch/site" && node scripts/check-diagram-lint.mjs "$c" --dist dist 2>&1); then
      log "$c: ${lint_out:-check-diagram-lint.mjs missing from the site}"
      rescue_worktree "$scratch/site" "lint-$c" "$ARCH" "$RACK"
      summary+=("$c: REFUSED by check-diagram-lint ($(grep -o '\bG[0-9]\b' <<<"${lint_out:-G0}" | sort -u | paste -sd' '))${RESCUED:+ — deliverables saved to $RESCUED}")
      fail=1; return 0
    fi
  done
  [ "$fleet_published" = 1 ] && git -C "$scratch/site" add src/data/fleet.json

  # The fallback index, refreshed by the driver. Bob's chat vectorises the
  # QUESTION live and reads this file for the articles; prod serves the copy
  # its own build makes, so this one only ever matters when the embedder is
  # down — which is exactly when a stale one hides the newest articles. It is
  # incremental (chunks keyed by a hash of their text), so a normal night
  # re-embeds one article, and `--soft` leaves it untouched when bge-m3 cannot
  # be reached: nothing to commit rather than a half index.
  # B's, like the rest of what the public copies feed: a D-only run leaves it
  local vect="public/bob-vectors.json" vect_out
  if [ "$RUN_B" != 1 ]; then
    git -C "$scratch/site" checkout -q -- "$vect" 2>/dev/null || true
  elif vect_out=$(cd "$scratch/site" && node scripts/build-bob-vectors.mjs --soft 2>&1); then
    log "index: $(tail -1 <<<"$vect_out")"
    if ! git -C "$scratch/site" diff --quiet -- "$vect"; then
      if python3 -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get('chunks') else 1)" \
           "$scratch/site/$vect" 2>/dev/null; then
        git -C "$scratch/site" add "$vect"
        summary+=("index: bob-vectors.json refreshed")
      else
        log "index: the rebuilt $vect has no chunks — leaving the committed one alone"
        git -C "$scratch/site" checkout -q -- "$vect" 2>/dev/null || true
        summary+=("index: FAILED (rebuilt file unusable)"); fail=1
      fi
    fi
  else
    log "index: could not rebuild $vect: $(tail -1 <<<"$vect_out")"
    git -C "$scratch/site" checkout -q -- "$vect" 2>/dev/null || true
    summary+=("index: bob-vectors.json NOT refreshed")
  fi

  git -C "$scratch/site" diff --cached --quiet \
    && { summary+=("$BD_LABEL: nothing to commit"); b_seen "$b_ok" "$scratch"; return 0; }
  git -C "$scratch/site" -c user.name=ludorl82 -c user.email=34710674+ludorl82@users.noreply.github.com \
    commit -q -m "Architecture and racks: nightly refresh

Automated (docs-and-drawings). The drawings come from public data only;
the hardware inventory (fleet.json) passed both guards (positive allowlist
and private denylist) before crossing over.

The commit carries what changed tonight; the model that drew is named
below.

$TRAILER"
  # This is the last moment the work exists anywhere: the RETURN trap takes
  # the scratch clone with it. If the push cannot land, bundle the commit
  # somewhere durable FIRST — a redraw costs two model sessions and a build,
  # and "it conflicted, so I threw it away" is not an acceptable ending.
  if ! push_rebase "$scratch/site" origin dev; then
    mkdir -p "$RESCUE_DIR"
    local rescue="$RESCUE_DIR/dev-$(date -u +%Y%m%dT%H%M%SZ).bundle"
    if git -C "$scratch/site" bundle create "$rescue" origin/dev..HEAD 2>/dev/null; then
      log "unpushed redraw saved: git fetch $rescue"
      summary+=("$BD_LABEL: FAILED to push — commit rescued to $rescue")
    else
      summary+=("$BD_LABEL: FAILED to push AND failed to rescue the commit")
    fi
    fail=1; return 0
  fi
  summary+=("$BD_LABEL: pushed ($(git -C "$scratch/site" rev-parse --short HEAD))")
  b_seen "$b_ok" "$scratch"
}

if ! { wants A || wants C; }; then
  :   # neither private session is this run's
elif [ "$priv_changed" = 1 ] || [ "$AUTHOR_PRIVATE" = night ]; then
  # 160, raised from 80 on 2026-08-09. A is the only session that has ever hit
  # its ceiling, and it did so on BOTH of its last two real attempts (08-08
  # 08:15 and 08-09 16:58, `Reached max turns (80)`) -- each time after making
  # correct edits it then could not report or commit. The budget was never
  # proportionate: A cross-checks four repos against 853 lines of prose on 80
  # turns, while C gets 50 for 127 lines. Cost is bounded by the gate above --
  # A only runs at all when the private repos actually moved.
  # the generated tables first, so A reads tonight's facts (no model; cheap)
  # (the tables are current-state.md's, so they belong to A)
  if wants A && [ -f "$NIGHT_DIR/placement.py" ]; then run_step placement run_placement; fi
  if wants A && [ "$AUTHOR_PRIVATE" = night ] && [ -f "$NIGHT_DIR/tables.py" ]; then run_step tables run_tables; fi
  if wants A && [ "$NIGHT_SHADOW" != 1 ] && [ -f "$NIGHT_DIR/hardware.py" ]; then
    # NIGHT_RESUME=0 on purpose: the step is read-only, model-free and cheap, and
    # its Kuma monitor (Kuma 100, a 26 h window) only hears the night through it.
    # Resumed as "already done" it sent NO beat: after the extra 2026-12-12 evening
    # pass, 12-13's 04:45 run skipped it and the monitor went red at 21:46.
    NIGHT_RESUME=0 run_step hardware run_hardware
  fi
  if wants A; then run_step A reconcile_doc A current-state.md current-state-sync.md 160 120m; fi
  # physical-layout.md rotted for two weeks because nothing reconciled it
  # (2026-08-08: it still named a machine reimaged three days earlier). It
  # feeds the public fleet seed now, so that asymmetry is no longer free.
  # 120 turns, not the 50 of the Opus era: flash reads in more, smaller
  # steps (64-109 turns on session A in the 2026-09-13 bench) and hit 50 on
  # its first real C run without having edited a line yet.
  # Since 2026-12-12 that document is current-state.md's « Physical layout »
  # section, reconciled by A; C is retired and only says so.
  if wants C; then summary+=("C: retired (its document is a section of current-state.md since 2026-12-12, checked by A)"); fi
elif wants A && wants C; then
  summary+=("A+C: skipped (no private change)")
else
  summary+=("${LETTERS//[BD]/}: skipped (no private change)")
fi
# the seed also runs when the published one is still empty, so a first
# install fills it without waiting for a private-repo change
# The seed is D's input: a run without D neither reads nor regenerates it.
if wants D && [ "$NIGHT_SHADOW" != 1 ]; then fetch_published_seed; fi
if [ "$NIGHT_SHADOW" = 1 ]; then
  summary+=("seed, B, D: not in the shadow run")
elif ! wants D; then
  :
elif [ "$priv_changed" = 1 ] || [ "$(python3 -c "import json;print(len(json.load(open('$SEED_PUBLISHED'))['devices']))" 2>/dev/null || echo 0)" = 0 ]; then
  run_step seed run_fleet_seed
else
  summary+=("seed: skipped (no private change)")
fi

# A CHANGED SEED IS ITSELF A REASON TO PUBLISH.
#
# Everything that gates, publishes and draws the seed — the JSON parse, the
# denylist, scan-public.py, session D — lives inside run_session_b, which only
# runs when the PUBLIC snapshots moved. So a freshly regenerated fleet.json
# reached the site only by accident, when an unrelated snapshot happened to
# change in the same run. That is why the site's copy sat months stale while
# the seed regenerated locally every night: the two ran on unrelated triggers,
# and run_fleet_seed reports only failures, so success was silent by
# construction.
#
# Found 2026-08-19, the run that finally wrote a correct seed (gaming-01, no
# vm-03) and then published nothing, summarising itself as
# "B: skipped (no public change)".
# Compare the DEVICES, not the bytes: the publish step stamps `generated` into
# the site copy while FLEET_OUT leaves it null, so a byte compare would always
# differ and would run session B every night, defeating the cheap skip.
# What wakes each drawing (2026-12-12, when B and D came apart): B, the public
# copies moving; D, the same or a seed that differs from the published one.
# Before, a changed seed set pub_changed and so woke B too, for nothing.
d_go=0
if [ "$NIGHT_SHADOW" = 1 ]; then
  pub_changed=0
elif ! wants D; then
  :
elif [ "$pub_changed" = 1 ]; then
  d_go=1
elif [ -s "$FLEET_OUT" ]; then
  if ! python3 - "$FLEET_OUT" "$SEED_PUBLISHED" <<'PYSEEDCMP'
import json, sys
def devices(path):
    with open(path) as f:
        return json.load(f).get("devices", [])
try:
    a, b = devices(sys.argv[1]), devices(sys.argv[2])
except Exception:
    sys.exit(1)          # unreadable/missing published copy: treat as changed
sys.exit(0 if a == b else 1)
PYSEEDCMP
  then
    log "fleet seed differs from the published copy — publishing on its own merits"
    d_go=1
  fi
fi

# NOT `[ ... ] && run_session_b || summary+=(skipped)`: that reads a FAILING
# session as "skipped (no public change)" — the most reassuring sentence in
# the vocabulary — and leaves fail=0. Being the left side of `||` also
# suppressed `set -e` inside the function, so every unguarded command in it
# failed quietly. An `if` restores both.
RUN_B=0; RUN_D="$d_go"
if wants B && [ "$pub_changed" = 1 ]; then RUN_B=1; fi
# the step's name, for the night's state: B when B draws (with or without D,
# as before), D when D draws alone
if [ "$RUN_B" = 1 ]; then run_step B run_session_b
elif [ "$RUN_D" = 1 ]; then run_step D run_session_b
fi
if [ "$NIGHT_SHADOW" != 1 ]; then
  if wants B && [ "$RUN_B" = 0 ]; then summary+=("B: skipped (no public change)"); fi
  if wants D && [ "$RUN_D" = 0 ]; then summary+=("D: skipped (neither the public copies nor the fleet seed moved)"); fi
fi

# WHAT THE NIGHT MISSES, ONCE A WEEK (2026-12-09). Its false alarms are
# measured every morning by Opus; what it lets through was measured by nobody.
# recall.sh plants known errors in a throwaway copy of current-state.md and
# has them judged by the same session (nothing pushed, nothing written outside
# the state dir). One line in the summary; a failure here never fails the night.
if wants A && [ "$AUTHOR_PRIVATE" = night ] && [ "$NIGHT_SHADOW" != 1 ] \
   && [ "$(date +%u)" = "${NIGHT_RECALL_DAY:-7}" ] && [ -x "$NIGHT_DIR/recall.sh" ]; then
  mkdir -p "$STATE_DIR/logs"
  recall=$("$NIGHT_DIR/recall.sh" "$STATE_DIR/night" 2>>"$STATE_DIR/logs/recall.err" | tail -1) || true
  summary+=("${recall:-recall: no result (see $STATE_DIR/logs/recall.err)}")
fi

# --------------------------------------------------------------------------
# 4. Bookkeeping + honesty
# --------------------------------------------------------------------------
if [ "$AUTHOR" = qwen ] && [ "$NIGHT_SHADOW" != 1 ]; then
  if [ "$HOSTED_NEEDED" = 1 ]; then
    models="$QWEN_MODEL_PRIVATE"; [ "$QWEN_MODEL_PUBLIC" != "$QWEN_MODEL_PRIVATE" ] && models+="/$QWEN_MODEL_PUBLIC"
    summary+=("cost: $QWEN_COST_USD USD on $models")
  else
    summary+=("hosted: none (every session local, on bob)")
  fi
fi
msg=$(printf '%s; ' "${summary[@]}")
log "$msg"
reported=1
if [ "$NIGHT_SHADOW" != 1 ]; then
  if [ "$fail" = 0 ]; then printf '%s' "$heads" > "$STATE"; fi
  report_per_letter
  exit "$fail"
fi
# the shadow run: its single monitor, its single message
if [ "$fail" = 0 ]; then
  printf '%s' "$heads" > "$STATE"
  kuma up "$msg"
  # A GREEN RUN THAT SKIPPED ITS PRIVATE SESSIONS STILL SPEAKS (2026-09-17).
  #
  # Quiet nights stay quiet: nothing reconciled, nothing redrawn, no buzz. But
  # that morning the nixos-iac drift check was red, the gate skipped A and C,
  # and the job ended green without a word — the only trace was "skipped
  # (not-green: monitor 42 down)" in a log nobody opens. Kuma had rung for the
  # drift itself, not for the reviews it cost. A skip on the gate is a night
  # of documents nobody checked, so it is said, and said first.
  case "$msg" in
    *"skipped (not-green"*) notify "A/C (ombre) : sautées (dérive)" "$msg" ;;
    *reconciled*|*refreshed*|*redrawn*) notify "A/C (ombre)" "$msg" ;;
  esac
  exit 0
else
  kuma down "$msg"
  notify "A/C (ombre) : ÉCHEC" "$msg"
  exit 1
fi
