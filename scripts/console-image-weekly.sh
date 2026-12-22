#!/usr/bin/env bash
# Rebuild the console's personal image and propose it — HOST side.
#
# Run weekly on the console's host by console-image-weekly.service (root). It
# builds the image of ludorl82/.shell-scripts `console/` on top of a freshly
# pulled ludorl82/console, starts it once, pushes it to the lab's registry and
# hands the digest to console-image-pr.sh, which opens the pull request that
# changes the pin. NOTHING here touches the running container: the console
# only changes when a person merges that pull request.
#
# The manual procedure this replaces is labo/console-image-build.md.
#
#   CONSOLE_IMAGE_REPO     registry/name to push to             (required)
#   CONSOLE_IMAGE_CA       private CA certificate to trust      (optional)
#   CONSOLE_IMAGE_PR_CMD   command run as: <cmd> <digest> <rev> <versions file>
#                          unset = build, test and push only
#   CONSOLE_IMAGE_SHARE    directory that command can read      (with PR_CMD)
#   CONSOLE_IMAGE_REF      branch of .shell-scripts             (default main)
#   CONSOLE_IMAGE_NO_PUSH  set = stop after the smoke test (a trial run)
set -euo pipefail

repo="${CONSOLE_IMAGE_REPO:?registry/name to push to}"
ref="${CONSOLE_IMAGE_REF:-main}"
user=ludorl82
tag="$repo:weekly"

work="$(mktemp -d /tmp/console-image.XXXXXX)"
trap 'rm -rf "$work"' EXIT

log() { echo "console-image: $*"; }

# The build context, from the public repository rather than from the home of
# whoever is logged in: what gets built is what is committed.
git clone -q --depth 1 --branch "$ref" https://github.com/ludorl82/.shell-scripts "$work/src"
ctx="$work/src/console"
rev="$(git -C "$work/src" rev-parse --short HEAD)"

# The private CA is not in that repository (it is public): stage it here. The
# Dockerfile copies the whole directory, so without it the image still builds,
# only without trust in the lab's own TLS.
mkdir -p "$ctx/ca-certs"
if [ -n "${CONSOLE_IMAGE_CA:-}" ] && [ -r "$CONSOLE_IMAGE_CA" ]; then
  install -m 0644 "$CONSOLE_IMAGE_CA" "$ctx/ca-certs/private-ca.crt"
else
  log "no private CA staged: the image will not trust internal hosts"
fi

previous="$(docker image inspect --format '{{.Id}}' "$tag" 2>/dev/null || true)"

# --pull and --no-cache are the point: a cached build replays last week's apt
# layers and upgrades nothing.
log "building $tag from .shell-scripts@$rev"
docker build --pull --no-cache \
  --build-arg "USER=$user" --build-arg UID=1000 --build-arg GID=1000 \
  --tag "$tag" "$ctx" > "$work/build.log" 2>&1 || {
    tail -n 40 "$work/build.log" >&2
    log "build failed"; exit 1
  }

# Smoke test BEFORE anything is pushed: a pin to a broken image takes the
# console down. The entry shim is checked by name because losing it changes
# the console's ssh identity without breaking anything visibly.
entry="$(docker image inspect --format '{{json .Config.Entrypoint}}' "$tag")"
if [ "$entry" != '["/usr/local/bin/console-entry.sh"]' ]; then
  log "unexpected entrypoint $entry: the host-key shim is missing"; exit 1
fi
versions="$(docker run --rm --entrypoint sh "$tag" -ec '
  test "$(id -u '"$user"')" = 1000
  test -x /usr/local/bin/console-entry.sh
  test -x /usr/local/bin/entrypoint.sh
  command -v sshd zsh git curl jq python3 node npm >/dev/null
  . /etc/os-release
  echo "os: $PRETTY_NAME"
  echo "nvim: $(nvim --version | head -n 1)"
  echo "tmux: $(tmux -V)"
  echo "kubectl: $(kubectl version --client 2>/dev/null | head -n 1)"
  echo "gh: $(gh --version | head -n 1)"
  echo "aws: $(aws --version 2>&1 | cut -d" " -f1)"
  echo "tofu: $(tofu version | head -n 1)"
')" || { log "smoke test failed"; exit 1; }
log "smoke test passed"
printf '%s\n' "$versions"

if [ -n "${CONSOLE_IMAGE_NO_PUSH:-}" ]; then
  log "trial run: not pushed"; exit 0
fi

docker push "$tag" > "$work/push.log" 2>&1 || {
  tail -n 20 "$work/push.log" >&2
  log "push failed"; exit 1
}
# The digest the REGISTRY stored for this push, as the unit will reference it.
digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$tag" \
          | grep -F "$repo@" | head -n 1 | cut -d@ -f2)"
case "$digest" in
  sha256:????????????????????????????????????????????????????????????????) ;;
  *) log "could not read the pushed digest (got '$digest')"; exit 1 ;;
esac
log "pushed $repo@$digest"

# Last week's build, unless something still uses it (the running console does
# when its pull request was merged): rmi refuses an image in use, which is the
# check. The build cache is trimmed by age.
if [ -n "$previous" ] && [ "$previous" != "$(docker image inspect --format '{{.Id}}' "$tag")" ]; then
  docker rmi "$previous" >/dev/null 2>&1 || true
fi
docker builder prune -f --filter until=336h >/dev/null 2>&1 || true

if [ -n "${CONSOLE_IMAGE_PR_CMD:-}" ]; then
  share="${CONSOLE_IMAGE_SHARE:?directory the pull-request command can read}"
  install -d -m 0755 "$share"
  printf '%s\n' "$versions" > "$share/versions.txt"
  chmod 0644 "$share/versions.txt"
  # shellcheck disable=SC2086  # a command line, split on purpose
  $CONSOLE_IMAGE_PR_CMD "$digest" "$rev" "$share/versions.txt"
fi
