#!/usr/bin/env bash
# RELAY (2026-12-12). The A-D driver is now docs-and-drawings.sh: it reconciles
# the docs (A, C) and redraws the site's drawings (B, D). This relay covers the
# minutes between the merge and comin deploying coquille, when a forced-command
# key can still name the old script (run-from-master.sh reads master, the keys
# come from comin). Remove it once nothing calls it.
exec "$(cd "$(dirname "$0")" && pwd)/docs-and-drawings.sh" "$@"
