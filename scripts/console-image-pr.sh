#!/usr/bin/env bash
# Propose a freshly built console image — CONSOLE side.
#
#   console-image-pr.sh <sha256:digest> <.shell-scripts revision> <versions file>
#
# Run inside the console container, as its user, by console-image-weekly.sh:
# that is where git and an authenticated gh live. It changes the digest pinned
# for the console's host in nixos-iac and opens a pull request, or updates the
# one still open from an earlier week: there is never more than one.
#
# It never merges. Merging recreates the container, which ends every session
# running in it; the windows come back from the snapshot, but a person picks
# the moment.
#
#   CONSOLE_IMAGE_PIN_REPO  repository holding the pin   (default ludorl82/nixos-iac)
#   CONSOLE_IMAGE_PIN_FILE  file holding it              (default hosts/coquille/configuration.nix)
#   CONSOLE_IMAGE_DRY_RUN   set = show the diff, push nothing
set -euo pipefail

digest="${1:?digest}"
rev="${2:?.shell-scripts revision}"
versions_file="${3:?versions file}"
pin_repo="${CONSOLE_IMAGE_PIN_REPO:-ludorl82/nixos-iac}"
pin_file="${CONSOLE_IMAGE_PIN_FILE:-hosts/coquille/configuration.nix}"
branch=console-image-weekly

log() { echo "console-image-pr: $*"; }

# Everything below is interpolated into a sed expression, a commit message and
# a pull request: accept exactly what a digest and a short revision look like.
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { log "not a digest: $digest"; exit 1; }
[[ "$rev" =~ ^[0-9a-f]{7,40}$ ]] || { log "not a revision: $rev"; exit 1; }
versions="$(head -c 2000 "$versions_file" | tr -cd '[:alnum:][:space:].,:;()/_+-' )"

work="$(mktemp -d /tmp/console-image-pr.XXXXXX)"
trap 'rm -rf "$work"' EXIT

# A clone of its own: the repositories under ~/git are shared between sessions
# and must not have their branch changed under them.
gh repo clone "$pin_repo" "$work/repo" -- -q --depth 1
cd "$work/repo"
base="$(git rev-parse --abbrev-ref HEAD)"

pin='homelab\.console\.image = "[^"@]*/console-personal@'
if [ "$(grep -c -E "^[[:space:]]*${pin}sha256:[0-9a-f]{64}\";" "$pin_file")" != 1 ]; then
  log "expected exactly one console image pin in $pin_file"; exit 1
fi
current="$(grep -o -E "${pin}sha256:[0-9a-f]{64}" "$pin_file" | grep -o -E 'sha256:[0-9a-f]{64}')"
if [ "$current" = "$digest" ]; then
  log "$digest is already pinned; nothing to propose"; exit 0
fi

sed -i -E "s#(${pin})sha256:[0-9a-f]{64}#\1${digest}#" "$pin_file"
git diff --stat | tail -n 1
if [ "$(git diff --numstat | cut -f1,2)" != "1	1" ]; then
  log "the change is not the one line expected; stopping"; exit 1
fi

today="$(date -u +%Y-%m-%d)"
title="console: weekly image rebuild ($today)"
body="Weekly rebuild of the console's image, from \`ludorl82/.shell-scripts\` at \`$rev\` on top of a freshly pulled \`ludorl82/console\`. Built, started once and pushed by \`console-image-weekly.service\` on the console's host.

\`\`\`
$versions
\`\`\`

- New: \`$digest\`
- Replaces: \`$current\`

**Merging recreates the console container.** Every Claude Code and OpenCode session in it stops; their tmux windows are reopened on the same conversations from the snapshot (\`console-claude-session\`), a plain shell or an editor is not. Merge at a quiet moment. Not merging is fine: next week's rebuild replaces this pull request.

To roll back, revert the merge: the previous image is still in the host's local store."

if [ -n "${CONSOLE_IMAGE_DRY_RUN:-}" ]; then
  git --no-pager diff
  printf '%s\n\n%s\n' "$title" "$body"
  log "dry run: nothing pushed"; exit 0
fi

git checkout -q -B "$branch"
git add -- "$pin_file"
git commit -q -m "$title

Built from ludorl82/.shell-scripts@$rev. Replaces $current."
# The branch belongs to this job alone and is rebuilt from the default branch
# every week, hence the force.
git push -q --force origin "$branch"

open="$(gh pr list -R "$pin_repo" --head "$branch" --state open --json number -q '.[0].number // empty')"
if [ -n "$open" ]; then
  gh pr edit "$open" -R "$pin_repo" --title "$title" --body "$body" >/dev/null
  log "updated pull request #$open of $pin_repo"
else
  url="$(gh pr create -R "$pin_repo" --base "$base" --head "$branch" --title "$title" --body "$body")"
  log "opened $url"
fi
