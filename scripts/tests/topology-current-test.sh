#!/usr/bin/env bash
# topology.json is generated from the tree by scripts/emit-topology.py and
# read by labodeludo.dev's architecture page. Until 2026-12-21 the sanitizer
# regenerated it at every nightly publication; the repository is public now
# and nothing regenerates it, so this test fails a change that leaves it
# stale. To fix: python3 scripts/emit-topology.py . && git add topology.json
set -euo pipefail
here=$(cd "$(dirname "$0")/../.." && pwd)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
git -C "$here" ls-files -z | (cd "$here" && xargs -0 cp --parents -t "$t")
rm -f "$t/topology.json"
python3 "$here/scripts/emit-topology.py" "$t" >/dev/null
if diff -u "$here/topology.json" "$t/topology.json" > "$t/diff"; then
  echo "ok - topology.json matches the tree"
else
  head -40 "$t/diff"
  echo "not ok - topology.json is stale: python3 scripts/emit-topology.py . && git add topology.json"
  exit 1
fi
