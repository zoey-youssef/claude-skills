#!/usr/bin/env bash
# Tests check_grafana.py and move_finished.py on made-up folders, with an sftp that copies to a local folder.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
fails=0
ok() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: '$2', not '$3'"; fails=$((fails + 1)); fi; }
has() { case "$2" in *"$3"*) echo "ok: $1" ;; *) echo "FAIL: $1: no '$3' in: $2"; fails=$((fails + 1)) ;; esac; }
export SUPERVISOR_DIR="$t/s" FAKE_SERVER="$t/server" PATH="$t/bin:$PATH"
mkdir -p "$t/bin" "$t/server/work/grafana/dashboards" "$t/s/tmp/done/runs" "$t/s/tmp/other" "$t/s/tmp/done/.venv" "$t/s/scratch/grafana/out"
cat > "$t/bin/sftp" <<'PY'
#!/usr/bin/env python3
import os, shlex, shutil, sys
root = os.environ["FAKE_SERVER"]
for line in sys.stdin:
    soft = line.startswith("-"); a = shlex.split(line.lstrip("-"))
    try:
        if a[0] == "mkdir": os.makedirs(root + a[1], exist_ok=True)
        if a[0] == "put": shutil.copy(a[1], root + a[2])
        if a[0] == "get":
            shutil.copy(root + a[1], a[2])
            if os.environ.get("SPOIL") and a[1].endswith(".tar"): open(a[2], "ab").write(b"x")
    except OSError:
        if not soft: sys.exit(1)
PY
chmod +x "$t/bin/sftp"

# --- move_finished.py
move() { python3 "$here/move_finished.py" "$@" 2>&1; }
d="$t/s/tmp/done"
echo data > "$d/runs/a.pt"; echo used > "$d/runs/b.pt"; echo '{}' > "$d/runs/feed.jsonl"; echo '{}' > "$d/runs/status.json"
echo changes > "$d/runs/c.txt"; echo lib > "$d/.venv/lib"; ln -s a.pt "$d/runs/link"; ln -s "$d/runs/b.pt" "$t/s/tmp/other/needs-b"
has "nothing is deleted before it was copied" "$(move delete tmp/done)" "isn't copied yet"
ok "and everything is still there" "$(cat "$d/runs/a.pt")" data
has "a copy that came back different stops it" "$(SPOIL=1 move copy tmp/done)" "isn't the same"
has "and doesn't count as copied" "$(move delete tmp/done)" "isn't copied yet"
has "copies and compares" "$(move copy tmp/done)" "copied and compared: tmp-done, 6 files"
has "a second time it has nothing to do" "$(move copy tmp/done)" "there already"
echo new > "$d/runs/c.txt"; echo later > "$d/runs/later.txt"
has "says what changed since" "$(move delete tmp/done)" "changed since, kept: "
ok "only what was copied and isn't needed is gone" "$(cd "$d" && find . -type f | sort | tr '\n' ' ')" "./.venv/lib ./runs/b.pt ./runs/c.txt ./runs/feed.jsonl ./runs/later.txt ./runs/status.json "
mkdir "$t/back" && tar -xf "$t/server/training/experiment-runs/tmp-done.tar" -C "$t/back"
ok "the server's tar has it" "$(cat "$t/back/tmp-done/runs/a.pt")" data
for bad in tmp . ../x /etc "tmp/nothing"; do has "refuses $bad" "$(move delete "$bad")" "not a folder"; done

# --- check_grafana.py
check() { python3 "$here/check_grafana.py" "$@" 2>&1; echo "exit $?"; }
g="$t/s/scratch/grafana"
echo 'SOURCES = [("known", "known/chain", "pong")]' > "$g/export.py"
dash() { echo "{\"templating\": {\"list\": [{\"name\": \"game\", \"options\": [{\"value\": \"$1\"}]}]}, \"panels\": []}" > "$g/game-training.json"; }
train() { mkdir -p "$t/s/tmp/$1/trained/runs/a"; echo "{\"t\": ${2:-1}}" > "$t/s/tmp/$1/trained/runs/a/feed.jsonl"; }
sent() { mkdir -p "$g/out/known/a"; echo '{"game": "pong"}' > "$g/out/known/a/curve.jsonl"; echo x > "$g/out/known/a/.curve.jsonl.sent"; }
dash pong
has "nothing trains" "$(check)" "fine: nothing trains"
train known/chain/trial; has "a trial doesn't count" "$(check)" "fine: nothing trains"
train known/chain "$(($(date +%s) - 1200))"; has "a run that began 20 minutes ago has time" "$(check)" "exit 0"
train known/chain; has "nothing was sent" "$(check)" "known/a trains, but nothing was sent"
sent; has "all is well" "$(check)" "fine: known (pong)"
touch -t 202001010000 "$g/out/known/a/.curve.jsonl.sent"
train known/chain "$(date +%s)"; has "a run that goes on after hours has time too" "$(check)" "exit 0"
train known/chain "$(($(date +%s) - 3600))"; has "sending stopped" "$(check)" "nothing was sent for 30 minutes"
sent; dash chess; has "a game that no dashboard has" "$(check)" "known is pong, which no dashboard lets you pick"
dash pong; has "a dashboard that isn't on the server" "$(check --server)" "on the server isn't the one here"
cp "$g/game-training.json" "$t/server/work/grafana/dashboards/"; has "the same on the server" "$(check --server)" "exit 0"
train new/chain; out="$(check)"; has "an experiment nobody added" "$out" "tmp/new/chain trains, but isn't in export.py's SOURCES"; has "is a failure" "$out" "exit 1"
touch -t 202001010000 "$t/s/tmp/new/chain/trained/runs/a/feed.jsonl"; has "an old log isn't a run" "$(check)" "exit 0"

[ "$fails" -eq 0 ] && { echo "all tests passed"; exit 0; }
echo "$fails failed"; exit 1
