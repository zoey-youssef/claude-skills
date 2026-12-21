#!/bin/sh
# Stop and remove every background session with the given name (a finished worker).
# Usage: stop_worker.sh <name>...
# Exit 0 when each name matched at least one session, 1 when one matched none, 2 on misuse.
# CLAUDE_BIN overrides the claude binary (tests).
[ $# -ge 1 ] || { echo "usage: stop_worker.sh <name>..." >&2; exit 2; }
claude=${CLAUDE_BIN:-claude}
list=$("$claude" agents --json --all) || { echo "claude agents failed" >&2; exit 2; }
rc=0
for name in "$@"; do
  ids=$(printf '%s' "$list" | python3 -c '
import json, sys
name = sys.argv[1]
for a in json.load(sys.stdin):
    if a.get("name") == name:
        print(a["id"])' "$name")
  if [ -z "$ids" ]; then
    echo "no session named $name"
    rc=1
    continue
  fi
  for id in $ids; do
    "$claude" stop "$id" >/dev/null 2>&1  # already stopped is fine
    if "$claude" rm "$id" >/dev/null 2>&1; then
      echo "stopped and removed $name ($id)"
    else
      echo "stopped $name ($id); rm failed" >&2
      rc=1
    fi
  done
done
exit $rc
