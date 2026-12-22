#!/usr/bin/env bash
# Tests board.py on a made-up ledger.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
cat > "$d/ledger.md" <<'L'
# Supervisor ledger

| id | stage | next action | title | plain | group |
| --- | --- | --- | --- | --- | --- |
| a | implementing | x | Task A | Doing it | Main |
| a-b | implementing | x | Task AB | Running | Main |
| c | planned | x | Task C | — | — |
| d | blocked | x | Task D | Broken | Main |
| e | awaiting-approval | x | Task E | Asked | Main |
| parked | planned | x | — | — | — |

## Needs Zoey
- Pick one

## GPU slot
- none
L
echo '[{"name":"a-b-review-1","status":"busy"},{"name":"a","status":"idle"},{"name":"c-x","status":"idle"}]' > "$d/s.json"
echo '{"session":{"percentUsed":4,"resetsAt":"t"},"week":{"percentUsed":5,"resetsAt":"u"}}' > "$d/u.json"
python3 "$here/board.py" --ledger "$d/ledger.md" --sessions "$d/s.json" --usage "$d/u.json" --machine "Mac=busy=yes" --out "$d/o.json"
python3 - "$d/o.json" <<'P'
import json, sys
b = json.load(open(sys.argv[1]))
s = {t["id"]: t["state"] for t in b["tasks"]}
assert s == {"a": "waiting", "a-b": "working", "c": "queued", "d": "stuck", "e": "you"}, s
assert b["needs"] == ["Pick one"] and b["machines"] == [{"name": "Mac", "text": "busy=yes"}]
assert [t["group"] for t in b["tasks"] if t["id"] == "c"] == ["Everything else"] and b["usage"]["week"]["percent"] == 5
P
sed -i.bak 's/- Pick one/- none/' "$d/ledger.md"
python3 "$here/board.py" --ledger "$d/ledger.md" --sessions "$d/s.json" --usage "$d/none" | python3 -c 'import json,sys; b=json.load(sys.stdin); assert b["needs"]==[] and b["usage"] is None'
sed -i.bak 's/| Main |$/| Main | extra |/' "$d/ledger.md"
if python3 "$here/board.py" --ledger "$d/ledger.md" --sessions "$d/s.json" 2>/dev/null; then echo "a malformed row passed"; exit 1; fi
echo "board: all passed"
