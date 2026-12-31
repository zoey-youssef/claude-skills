#!/bin/sh
# Tests ci_minutes.py with a stand-in gh. No network.
set -eu
here=$(cd "$(dirname "$0")" && pwd); t=$(mktemp -d); trap 'rm -r "$t"' EXIT
mkdir "$t/bin"; cat > "$t/bin/gh" <<'G'
#!/usr/bin/env python3
import datetime, json, os, sys
u = sys.argv[2]; day = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
open(os.environ["HOME"] + "/calls", "a").write(u + "\n")
if os.path.exists(os.environ["HOME"] + "/broken"): sys.exit("no network")
def job(sec, label="ubuntu-24.04", how="success", runner=5):
    return {"started_at": day + "T00:00:00Z", "completed_at": day + "T00:%02d:%02dZ" % (sec // 60, sec % 60), "labels": [label], "conclusion": how, "runner_id": runner}
if u.startswith("user/repos"): print(json.dumps([{"full_name": "a/b", "pushed_at": day + "T00:00:00Z"}, {"full_name": "a/old", "pushed_at": "2020-01-01T00:00:00Z"}]))
elif "/jobs" in u: print(json.dumps({"jobs": {"1": [job(5), job(61), job(90, how="skipped"), job(30, runner=0)], "2": [job(61, "windows-latest"), job(1, "macos-15"), job(600, "self-hosted")]}[u.split("/")[5]]}))
else: print(json.dumps({"workflow_runs": [{"id": 1, "run_attempt": 1, "status": "completed"}, {"id": 2, "run_attempt": 1, "status": "in_progress"}]}))
G
chmod +x "$t/bin/gh"; export HOME="$t" PATH="$t/bin:$PATH"
fail() { echo "FAIL: $1"; exit 1; }
run() { code=0; out=$(python3 "$here/ci_minutes.py" "$@" 2>&1) || code=$?; }
run; [ $code = 0 ] || fail "under the limit: $code $out"
echo "$out" | grep -q "about 17 of" || fail "1 + 2, and 4 on Windows and 10 on macOS: $out"
: > "$t/calls"; run; [ "$(grep -c /jobs "$t/calls")" = 1 ] || fail "a finished run is asked for once, a running one again"
run --stop-at 17; [ $code = 1 ] || fail "at the limit: $code"
run --hook origin git@x --stop-at 17; [ $code = 1 ] || fail "the hook at the limit: $code"
touch "$t/broken"; run --hook origin git@x; [ $code = 2 ] || fail "a count that can't be made refuses: $code"
GTH_CI_MINUTES_OK=1 run --hook origin git@x; [ $code = 0 ] || fail "a person can pass it by: $code"
echo ok
