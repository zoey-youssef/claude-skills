#!/usr/bin/env bash
# Tests for compaction_extract.py's condensing step (no model), on a made-up transcript.
# Usage: test_compaction_extract.sh
set -u

here="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

python3 - "$scratch/t.jsonl" <<'PY'
import json, sys
def at(m): return f"2026-01-01T10:{m:02}:00.000Z"
def user(m, text, **more): return {"type": "user", "timestamp": at(m), "message": {"content": text}, **more}
def says(m, text): return {"type": "assistant", "timestamp": at(m), "message": {"content": [{"type": "text", "text": text}]}}
def queued(m, prompt, kind): return {"type": "attachment", "timestamp": at(m), "attachment": {
    "type": "queued_command", "prompt": prompt, "origin": {"kind": kind}}}
mid = queued(4, "sent mid-turn", "human")
records = [
    queued(0, "before the compaction", "human"),
    {"type": "system", "subtype": "compact_boundary", "timestamp": at(1)},
    user(2, "typed first", origin={"kind": "human"}),
    says(3, "working on it"),
    says(5, "still working"),
    mid,  # written after 5, when it was delivered
    mid,  # and repeated
    queued(6, [{"type": "text", "text": "with a\npicture"}, {"type": "image"}], "human"),
    queued(7, "a peer mid-turn", "peer"),
    queued(8, "a notification mid-turn", "task-notification"),
    {"type": "attachment", "timestamp": at(9), "attachment": {"type": "task_reminder", "content": "a reminder"}},
    user(10, "<cross-session-message from=\"x\">a peer</cross-session-message>"),
    user(11, "typed last", origin={"kind": "human"}),
]
with open(sys.argv[1], "w") as f:
    for r in records:
        f.write(json.dumps(r, separators=(",", ":")) + "\n")
PY
cat >"$scratch/want" <<'WANT'
2026-01-01T10:02:00 USER: typed first
2026-01-01T10:03:00 SUPERVISOR: working on it
2026-01-01T10:04:00 USER: sent mid-turn
2026-01-01T10:05:00 SUPERVISOR: still working
2026-01-01T10:06:00 USER: with a picture
2026-01-01T10:10:00 PEER: <cross-session-message from="x">a peer</cross-session-message>
2026-01-01T10:11:00 USER: typed last
WANT
python3 "$here/compaction_extract.py" --condense "$scratch/t.jsonl" >"$scratch/got" || { echo "FAIL: exit $?"; exit 1; }
if ! diff "$scratch/want" "$scratch/got"; then
  echo "FAIL: the condensed log differs (< wanted, > got)"
  exit 1
fi
echo "all tests passed"
