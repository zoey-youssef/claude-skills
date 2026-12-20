#!/usr/bin/env bash
# Tests for watch.py. Uses a scratch state file, a pinned clock (WATCH_NOW) and a fake gh.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
f="$scratch/watches.json"
failures=0

fail() { echo "FAIL: $*"; failures=$((failures + 1)); }
pass() { echo "ok:   $*"; }
W() { python3 "$here/watch.py" -f "$f" "$@"; }
expect() {
  local name="$1" want="$2"; shift 2
  "$@" >"$scratch/out" 2>"$scratch/err"
  local got=$?
  if [ "$got" -eq "$want" ]; then pass "$name"; else fail "$name: exit $got, want $want ($(cat "$scratch/err"))"; fi
}
has() { if grep -q -- "$2" "$scratch/out"; then pass "$1"; else fail "$1: no '$2' in: $(cat "$scratch/out")"; fi; }
hasnt() { if grep -q -- "$2" "$scratch/out"; then fail "$1: unexpected '$2' in: $(cat "$scratch/out")"; else pass "$1"; fi; }

# Fake gh: runs.json is what `gh run list` returns; gh_fail makes every call fail.
mkdir "$scratch/bin"
cat >"$scratch/bin/gh" <<GH
#!/usr/bin/env bash
[ -e "$scratch/gh_fail" ] && { echo "HTTP 403: API rate limit exceeded" >&2; exit 1; }
case "\$2" in
  repos/*/commits/*ambig) echo "HTTP 422: sha is ambiguous" >&2; exit 1 ;;
  repos/*/commits/*nope) echo "HTTP 404: No commit found" >&2; exit 1 ;;
  repos/*/commits/*) echo "\${2##*/}0000000000000000000000000000000000000000" | cut -c1-40 ;;
  list) cat "$scratch/runs.json" ;;
  view) echo '{"jobs":[{"name":"Test abc","conclusion":"failure"},{"name":"Post statuses","conclusion":"success"}]}' ;;
esac
GH
chmod +x "$scratch/bin/gh"
export PATH="$scratch/bin:$PATH"

export WATCH_NOW=2026-11-25T14:00   # a Wednesday
expect "add ci" 0 W add ci1 --note "site batch" ci o/r 0123456789abcdef
expect "short sha expanded" 0 W add short ci o/r abc1234
expect "short sha stored in full" 0 W show short
has "full sha stored" '"sha": "abc1234000000000000000000000000000000000"'
expect "ambiguous sha refused" 1 W add amb ci o/r abc1234ambig
expect "unknown sha refused" 1 W add unk ci o/r abc1234nope
expect "non-hex sha refused" 1 W add nonhex ci o/r zzzzzzzz
expect "remove short" 0 W remove short
expect "duplicate id refused" 1 W add ci1 ci o/r 0123456789abcdef
expect "bad ci spec refused" 1 W add bad ci norepo 123
expect "bad cron refused" 1 W add bad cron '61 * * * *'
expect "add cron Mon+Thu 14:23" 0 W add dependabot --note check cron '23 14 * * 1,4'
expect "add at" 0 W add remind at 2026-11-25T15:00
expect "add cmd" 0 W add build --timeout-min 10 cmd test -e "$scratch/built"

echo '[]' >"$scratch/runs.json"
expect "poll with nothing done" 0 W poll
if [ -s "$scratch/out" ]; then fail "no events expected: $(cat "$scratch/out")"; else pass "no events while runs are missing"; fi

echo '[{"databaseId":1,"name":"CI","status":"in_progress","conclusion":"","url":"u"}]' >"$scratch/runs.json"
expect "poll with a running run" 0 W poll
hasnt "running CI isn't done" '"watch": "ci1"'

echo '[{"databaseId":1,"name":"CI","status":"completed","conclusion":"failure","url":"u"}]' >"$scratch/runs.json"
WATCH_NOW=2026-11-25T14:03 expect "poll after CI failed" 0 W poll
has "ci failure event" '"outcome": "failure"'
has "failed job named" 'jobs not green: Test abc'
hasnt "green job not listed" 'Post statuses'
WATCH_NOW=2026-11-25T14:06 expect "done watch doesn't fire again" 0 W poll
hasnt "no second ci event" '"watch": "ci1"'

touch "$scratch/built"
WATCH_NOW=2026-11-25T14:06 expect "cmd success" 0 W poll
has "cmd event" '"watch": "build"'
expect "await a done cmd watch" 0 W await build
has "await prints outcome" 'build: success'
expect "await a failed ci watch exits 3" 3 W await ci1

W add slow --timeout-min 5 cmd false >/dev/null
WATCH_NOW=2026-11-25T14:20 expect "cmd timeout" 0 W poll
has "timeout outcome" '"outcome": "timeout"'

WATCH_NOW=2026-11-25T15:01 expect "at fires once due" 0 W poll
has "at fired" '"watch": "remind"'
hasnt "cron not due on Wednesday" '"watch": "dependabot"'

WATCH_NOW=2026-11-26T14:20 expect "Thursday before 14:23" 0 W poll
hasnt "cron not early" '"watch": "dependabot"'
WATCH_NOW=2026-11-26T14:25 expect "Thursday after 14:23" 0 W poll
has "cron fires on a pass after the minute" '"watch": "dependabot"'
WATCH_NOW=2026-11-26T14:28 expect "next pass" 0 W poll
hasnt "cron fires once per match" '"watch": "dependabot"'
WATCH_NOW=2026-12-03T14:40 expect "a week later" 0 W poll
has "cron keeps firing past 7 days" '"watch": "dependabot"'
expect "list" 0 W list
has "cron still active" 'dependabot	cron	active'

W add flaky ci o/r fedcba9876543210 >/dev/null
touch "$scratch/gh_fail"
for i in 1 2 3; do WATCH_NOW=2026-12-03T15:0$i W poll >/dev/null; done
WATCH_NOW=2026-12-03T15:04 expect "four gh errors" 0 W poll
hasnt "gh errors retried" '"watch": "flaky"'
WATCH_NOW=2026-12-03T15:05 expect "fifth gh error" 0 W poll
has "unknown after 5" '"outcome": "unknown"'
rm "$scratch/gh_fail"
WATCH_NOW=2026-12-03T14:00 W poll >"$scratch/out"
hasnt "a clock step back doesn't refire cron" '"watch": "dependabot"'

# wait returns the undelivered events at once; ack clears them; then wait polls (interval 1).
WATCH_NOW=2026-12-03T15:06 expect "wait returns pending events" 0 W wait --interval 1
ids=$(python3 -c 'import json,sys; print(" ".join(json.loads(l)["id"] for l in open(sys.argv[1])))' "$scratch/out")
expect "ack all" 0 W ack $ids
expect "ack unknown refused" 1 W ack nope@x
W add soon cmd test -e "$scratch/later" >/dev/null
( sleep 2; touch "$scratch/later" ) &
( sleep 20; pkill -f "watch.py -f $f wait" ) 2>/dev/null & watchdog=$!
WATCH_NOW=2026-12-03T15:10 expect "wait blocks until an event" 0 W wait --interval 1
kill "$watchdog" 2>/dev/null; wait "$watchdog" 2>/dev/null
has "wait woke on the new event" '"watch": "soon"'
expect "remove" 0 W remove soon
expect "remove unknown" 1 W remove soon
expect "await unknown" 1 W await soon

# --- tick ----------------------------------------------------------------------------------
# A fresh state dir (linear-poller-last and usage.json sit next to the watches file), UTC so
# WATCH_NOW and the usage file's Z times line up, and fakes for claude, security and Linear.
export TZ=UTC
mkdir "$scratch/tick"; td="$(cd "$scratch/tick" && pwd -P)"
f="$td/watches.json"
log="$td/claude.log"; : >"$log"
echo '[]' >"$td/agents.json"
cat >"$scratch/bin/fake-claude" <<CL
#!/usr/bin/env bash
case "\$1" in
  agents) cat "$td/agents.json" ;;
  stop|rm) echo "\$1 \$2" >>"$log" ;;
  --agent)
    [ -e "$td/claude_fail" ] && { echo "boom" >&2; exit 1; }
    [ -e "$td/claude_slow" ] && sleep 3
    name=""; while [ \$# -gt 1 ]; do [ "\$1" = -n ] && name=\$2; shift; done
    { echo "SPAWN \$name cwd=\$(pwd)"; echo "\$1"; echo "END"; } >>"$log" ;;
esac
CL
cat >"$scratch/bin/fake-security" <<SE
#!/usr/bin/env bash
echo "\$*" >>"$td/security_calls"
[ -e "$td/key" ] && { cat "$td/key"; exit 0; }
echo "security: The specified item could not be found in the keychain." >&2; exit 44
SE
cat >"$scratch/fake_linear.py" <<'PY'
import http.server, json, os, sys
d = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        with open(os.path.join(d, "linear_req"), "a") as f:
            f.write(json.dumps({"auth": self.headers.get("Authorization"),
                                "body": json.loads(body)}) + "\n")
        status = 200
        if os.path.exists(os.path.join(d, "linear_status")):
            status = int(open(os.path.join(d, "linear_status")).read())
        self.send_response(status)
        self.end_headers()
        self.wfile.write(open(os.path.join(d, "linear.json"), "rb").read())
    def log_message(self, *a):
        pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(os.path.join(d, "port.tmp"), "w") as f:
    f.write(str(s.server_port))
os.replace(os.path.join(d, "port.tmp"), os.path.join(d, "port"))  # never seen half-written
s.serve_forever()
PY
chmod +x "$scratch/bin/fake-claude" "$scratch/bin/fake-security"
python3 "$scratch/fake_linear.py" "$td" 2>"$scratch/linear_err" & linear_pid=$!
trap 'kill $linear_pid 2>/dev/null; wait $linear_pid 2>/dev/null; rm -rf "$scratch"' EXIT
# A cold CI runner can take seconds to start Python: wait up to 60 s, and stop the tests
# loudly if the fake never comes up, rather than letting every Linear check fail on its own.
for _ in $(seq 600); do
  [ -s "$td/port" ] && break
  kill -0 "$linear_pid" 2>/dev/null || break
  sleep 0.1
done
if [ ! -s "$td/port" ]; then
  echo "FAIL: the fake Linear server didn't start: $(cat "$scratch/linear_err")"
  exit 1
fi
export WATCH_CLAUDE="$scratch/bin/fake-claude" WATCH_SECURITY="$scratch/bin/fake-security"
export WATCH_LINEAR_URL="http://127.0.0.1:$(cat "$td/port")/graphql"
T() { python3 "$here/watch.py" -f "$f" tick; }
spawns() { grep -c '^SPAWN' "$log"; }
last_prompt() { awk '/^SPAWN/{p=""} {p=p $0 "\n"} END{printf "%s", p}' "$log" >"$scratch/out"; }
state() { python3 -c "import json,sys; s=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$f" "$1"; }
check() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3: got '$1', want '$2'"; fi; }
usage() { printf '{"session":{"percentUsed":%s,"resetsAt":"%s"},"week":{"percentUsed":%s,"resetsAt":"%s"}}' "$1" "$2" "$3" "$4" >"$td/usage.json"; }
usage 10 2026-12-20T17:40:00.000Z 20 2026-12-26T01:00:00.000Z

export WATCH_NOW=2026-12-20T10:00
W add w1 --notify gamma-page cmd true >/dev/null
W add m1 --note first cmd true >/dev/null
W add m2 --note second cmd echo two >/dev/null
W add ask --note "od-answers https://claude.ai/artifact/abc" cmd true >/dev/null

# No events yet at 10:00 for the cron; the cmd watches fire. One session, grouped per target.
expect "tick fires and dispatches" 0 T
check "$(spawns)" 1 "one delivery session"
last_prompt
has "session named by time" 'SPAWN deliver-1220-1000 cwd='"$td"
has "main goes to Supervisor" 'to: Supervisor'
has "worker target kept" 'to: gamma-page'
has "events for one target share a message" "ack: python3 $here/watch.py -f $f ack m1@2026-12-20T10:00 m2@2026-12-20T10:00"
has "detail in the text" 'watch m2 success: second'
has "answer gate passed on" 'gate: od-answers https://claude.ai/artifact/abc'
has "three messages" 'Deliver these 3 message'
check "$(state "s['events'][0]['dispatches']")" 1 "dispatch counted"

# Nothing is sent again before 15 minutes, with or without a delivery session.
WATCH_NOW=2026-12-20T10:01 expect "tick a minute later" 0 T
check "$(spawns)" 1 "no re-dispatch inside 15 min"
WATCH_NOW=2026-12-20T10:05 W ack m1@2026-12-20T10:00 m2@2026-12-20T10:00 ask@2026-12-20T10:00 >/dev/null

# One session at a time: a busy deliverer younger than 15 min blocks; an idle one is stopped.
busy() { printf '[{"id":"d1","name":"deliver-old","status":"%s","startedAt":%s},{"id":"x","name":"Supervisor","status":"busy","startedAt":0}]' \
  "$1" "$(python3 -c "import datetime as d,sys; print(int(d.datetime.fromisoformat(sys.argv[1]+'+00:00').timestamp()*1000))" "$2")" >"$td/agents.json"; }
busy busy 2026-12-20T10:14
WATCH_NOW=2026-12-20T10:15 expect "tick with a busy deliverer" 0 T
check "$(spawns)" 1 "no second session while one is busy"
if grep -q '^stop' "$log"; then fail "busy deliverer stopped"; else pass "busy deliverer left alone"; fi
busy idle 2026-12-20T10:14
WATCH_NOW=2026-12-20T10:16 expect "tick with an idle deliverer" 0 T
grep -q '^stop d1' "$log" && grep -q '^rm d1' "$log" && pass "idle deliverer stopped and removed" || fail "idle deliverer not stopped: $(cat "$log")"
check "$(spawns)" 2 "re-dispatch of the unacked event after 15 min"
last_prompt
has "only the unacked event" 'to: gamma-page'
hasnt "acked events not resent" 'to: Supervisor'
check "$(state "[e['dispatches'] for e in s['events'] if e['watch']=='w1'][0]")" 2 "second dispatch counted"
busy busy 2026-12-20T09:00
WATCH_NOW=2026-12-20T10:31 T >/dev/null
check "$(grep -c '^stop d1' "$log")" 2 "a deliverer busy past 15 min is stopped"
check "$(spawns)" 3 "and replaced"
W ack w1@2026-12-20T10:00 >/dev/null
echo '[{"id":"d2","name":"deliver-1220-1031","status":"idle","startedAt":0}]' >"$td/agents.json"
WATCH_NOW=2026-12-20T10:31 expect "tick after the deliverer acked" 0 T
grep -q '^stop d2' "$log" && pass "finished deliverer cleaned up on the next tick" || fail "finished deliverer lingers"
check "$(state "s['job']['delivery_open']")" False "no delivery session open"
echo '[{"id":"zz","name":"deliver-stray","status":"idle","startedAt":0}]' >"$td/agents.json"
WATCH_NOW=2026-12-20T10:31 T >/dev/null
if grep -q '^stop zz' "$log"; then fail "claude agents asked with nothing open"; else pass "claude agents not asked when idle"; fi
echo '[]' >"$td/agents.json"

# A failed spawn leaves the events due, so the next tick retries.
W add m3 cmd true >/dev/null
touch "$td/claude_fail"
WATCH_NOW=2026-12-20T10:32 expect "tick with claude failing" 0 T
has "spawn failure logged" "can't start deliver-1220-1032"
check "$(state "[e.get('dispatched_at') for e in s['events'] if e['watch']=='m3'][0]")" None "not marked dispatched"
rm "$td/claude_fail"
WATCH_NOW=2026-12-20T10:33 T >/dev/null
check "$(spawns)" 4 "retried on the next tick"
W ack m3@2026-12-20T10:32 >/dev/null

# Linear gate. No key: one error event, the window file untouched.
WATCH_NOW=2026-12-20T10:44 W add lin --note "linear-updates ZOE: act on it" cron '*/15 * * * *' >/dev/null
WATCH_NOW=2026-12-20T10:45 expect "linear tick without a key" 0 T
check "$(spawns)" 5 "no-key error delivered"
last_prompt
has "no-key event" 'watch lin error: linear-updates ZOE: act on it'
has "says how to store the key" 'security add-generic-password -s linear-api-key -a supervisor -w'
# The key lookup went to the fake, never to the real keychain.
check "$(cat "$td/security_calls" 2>/dev/null)" "find-generic-password -s linear-api-key -a supervisor -w" "the fake security was the one called"
[ -e "$td/linear-poller-last" ] && fail "window advanced after an error" || pass "window kept after an error"
W ack lin@2026-12-20T10:45 >/dev/null
WATCH_NOW=2026-12-20T11:00 expect "second failure inside the hour" 0 T
check "$(spawns)" 5 "errors rate-limited to once an hour"
check "$(state "[e['delivered'] for e in s['events'] if e['id']=='lin@2026-12-20T11:00'][0]")" True "suppressed error acked"

# With a key: only the user's activity since the window start is a hit.
key=lin_api_TESTKEY123
printf '%s\n' "$key" >"$td/key"
echo 2026-12-20T10:30:00Z >"$td/linear-poller-last"
cat >"$td/linear.json" <<'J'
{"data":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
 {"identifier":"ZOE-1","createdAt":"2026-12-01T00:00:00Z","state":{"name":"In Progress"},"labels":{"nodes":[{"name":"Supervisor"}]},
  "comments":{"nodes":[{"body":"looks good, merge it","createdAt":"2026-12-20T10:40:00Z"},{"body":"no wait","createdAt":"2026-12-20T10:41:00Z"},{"body":"old","createdAt":"2026-12-20T10:00:00Z"}]}},
 {"identifier":"ZOE-2","createdAt":"2026-12-01T00:00:00Z","state":{"name":"In Progress"},"labels":{"nodes":[{"name":"Supervisor"}]},
  "comments":{"nodes":[{"body":"Supervisor: done","createdAt":"2026-12-20T10:40:00Z"},{"body":"Duet: x","createdAt":"2026-12-20T10:40:00Z"},{"body":"Worker ZOE-2: y","createdAt":"2026-12-20T10:40:00Z"}]}},
 {"identifier":"ZOE-3","createdAt":"2026-12-20T10:50:00Z","state":{"name":"Backlog"},"labels":{"nodes":[]},"comments":{"nodes":[]}},
 {"identifier":"ZOE-4","createdAt":"2026-12-20T10:50:00Z","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"Supervisor"}]},"comments":{"nodes":[]}},
 {"identifier":"ZOE-5","createdAt":"2026-12-01T00:00:00Z","state":{"name":"Todo"},"labels":{"nodes":[{"name":"to-read"}]},"comments":{"nodes":[]}},
 {"identifier":"ZOE-6","createdAt":"2026-12-01T00:00:00Z","state":{"name":"Canceled"},"labels":{"nodes":[{"name":"decision"}]},"comments":{"nodes":[]}},
 {"identifier":"ZOE-7","createdAt":"2026-12-01T00:00:00Z","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"to-read"}]},"comments":{"nodes":[]}},
 {"identifier":"ZOE-8","createdAt":"2026-12-01T00:00:00Z","state":{"name":"Todo"},"labels":{"nodes":[{"name":"Supervisor"}]},"comments":{"nodes":[]}}
]}}}
J
WATCH_NOW=2026-12-20T11:15 expect "linear tick with hits" 0 T
check "$(spawns)" 6 "hits delivered"
last_prompt
has "unsigned comment, once per issue" 'ZOE-1 comment In Progress'
check "$(grep -c 'ZOE-1 comment' "$scratch/out")" 1 "duplicate hit lines merged"
hasnt "agents' comments dropped" 'ZOE-2'
has "new issue without the Supervisor label" 'ZOE-3 new Backlog'
hasnt "supervisor's own new issue dropped" 'ZOE-4'
has "to-read moved to Todo" 'ZOE-5 status Todo'
has "decision canceled" 'ZOE-6 status Canceled'
hasnt "to-read still in Backlog dropped" 'ZOE-7'
hasnt "other issue moved to Todo dropped" 'ZOE-8'
hasnt "no comment text" 'merge it'
python3 - "$td/linear_req" "$key" >"$scratch/out" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).read().splitlines()[-1])
v = r["body"]["variables"]
print("auth-ok" if r["auth"] == sys.argv[2] else "auth-bad", v["team"], v["since"])
PY
has "key sent as the Authorization header, team and window" 'auth-ok ZOE 2026-12-20T10:30:00Z'
check "$(sort -u "$td/security_calls" | wc -l | tr -d ' '):$(wc -l <"$td/security_calls" | tr -d ' ')" 1:3 "all 3 key lookups went to the fake"
check "$(cat "$td/linear-poller-last")" 2026-12-20T11:15:00Z "window advanced after a good check"
if grep -rq "$key" "$log" "$f" "$scratch/err" "$scratch/out" 2>/dev/null; then fail "key leaked"; else pass "key never logged or stored"; fi
W ack lin@2026-12-20T11:15 >/dev/null

echo '{"data":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' >"$td/linear.json"
WATCH_NOW=2026-12-20T11:30 expect "linear tick without hits" 0 T
check "$(spawns)" 6 "no session when nothing happened"
check "$(state "[e['delivered'] for e in s['events'] if e['id']=='lin@2026-12-20T11:30'][0]")" True "empty check acked"

echo 500 >"$td/linear_status"
echo '{"errors":[{"message":"internal"}]}' >"$td/linear.json"
WATCH_NOW=2026-12-20T12:15 expect "linear tick with an API error" 0 T
check "$(spawns)" 7 "API error delivered (an hour after the last)"
last_prompt
has "API error event" 'linear check failed: Linear API HTTP 500'
check "$(cat "$td/linear-poller-last")" 2026-12-20T11:30:00Z "window kept after an API error"
rm "$td/linear_status"
W remove lin >/dev/null
W ack lin@2026-12-20T12:15 >/dev/null

# The usage limit (formerly limit_waker.py): hold during it, wake once after the reset.
usage 100 2026-12-20T17:40:00.000Z 30 2026-12-26T01:00:00.000Z
W add m4 cmd true >/dev/null
WATCH_NOW=2026-12-20T17:00 expect "tick during a session limit" 0 T
has "held while limited" 'held until the usage limit resets'
check "$(spawns)" 7 "no dispatch during the limit"
check "$(state "s['job']['limit']['pending']")" 2026-12-20T17:40:00.000Z "session reset pending"
WATCH_NOW=2026-12-20T17:41 T >/dev/null
check "$(spawns)" 8 "held events go once the reset passes"
last_prompt
hasnt "no wake inside the grace period" 'Usage limit reset'
W ack m4@2026-12-20T17:00 >/dev/null
WATCH_NOW=2026-12-20T17:43 expect "tick after reset plus grace" 0 T
check "$(spawns)" 9 "wakes after reset plus grace"
last_prompt
has "wake note to the supervisor" 'Usage limit reset at 2026-12-20T17:40:00.000Z: resume'
has "wake note goes to Supervisor" 'to: Supervisor'
check "$(state "s['job']['limit']['woken']")" 2026-12-20T17:40:00.000Z "reset marked woken"
W ack usage-limit@2026-12-20T17:43 >/dev/null
WATCH_NOW=2026-12-20T17:50 T >/dev/null
check "$(spawns)" 9 "doesn't wake twice for one reset"

usage 100 2026-12-20T17:40:00.000Z 100 2026-12-26T01:00:00.000Z
python3 - "$f" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); s["job"]["limit"] = {}; json.dump(s, open(sys.argv[1], "w"))
PY
WATCH_NOW=2026-12-20T18:00 T >/dev/null
check "$(spawns)" 9 "week limit isn't woken at the session reset"
check "$(state "s['job']['limit']['pending']")" 2026-12-26T01:00:00.000Z "week reset pending"
WATCH_NOW=2026-12-26T01:05 T >/dev/null
last_prompt
has "wakes after the week reset" 'Usage limit reset at 2026-12-26T01:00:00.000Z'

rm "$td/usage.json"
WATCH_NOW=2026-12-26T02:00 expect "missing usage file doesn't stop the tick" 0 T
has "missing usage file logged" "can't read the usage file"

# --- tick: one failing stage doesn't stop the others ------------------------------------------
# Malformed usage files: logged like a missing one; the events are still saved and sent.
n=$(spawns)
for bad in '{"session":{"percentUsed":"lots","resetsAt":"2026-12-20T17:40:00Z"}}' \
           '{"session":{"percentUsed":100,"resetsAt":"soon"}}' '[]'; do
  n=$((n + 1)); m=$(printf '%02d' "$n")
  printf '%s' "$bad" >"$td/usage.json"
  W add "bad$m" cmd true >/dev/null
  WATCH_NOW=2026-12-27T10:$m expect "tick with usage.json $bad" 0 T
  has "bad usage file logged" "can't read the usage file"
  check "$(spawns)" "$n" "event still dispatched with usage.json $bad"
  check "$(state "[e['delivered'] for e in s['events'] if e['id']=='bad$m@2026-12-27T10:$m'][0]")" False "event saved"
  W ack "bad$m@2026-12-27T10:$m" >/dev/null
done
usage 10 2026-12-28T17:40:00.000Z 20 2027-01-02T01:00:00.000Z

# A Linear reply of the wrong shape, and a note without a team, become error events.
echo '{"data":{"viewer":{}}}' >"$td/linear.json"
echo 2026-12-27T09:00:00Z >"$td/linear-poller-last"
WATCH_NOW=2026-12-27T11:00 W add lin2 --note "linear-updates ZOE" at 2026-12-27T11:00 >/dev/null
WATCH_NOW=2026-12-27T11:00 expect "tick with a malformed Linear reply" 0 T
last_prompt
has "shape error delivered" 'linear check failed: Linear API reply has no data.issues'
check "$(cat "$td/linear-poller-last")" 2026-12-27T09:00:00Z "window kept after a malformed reply"
W ack lin2@2026-12-27T11:00 >/dev/null
WATCH_NOW=2026-12-27T12:00 W add lin3 --note "linear-updates " at 2026-12-27T12:00 >/dev/null
WATCH_NOW=2026-12-27T12:00 expect "tick with a teamless note" 0 T
last_prompt
has "teamless note is an error event" "no team in the note"
W ack lin3@2026-12-27T12:00 >/dev/null

# The crash the review reproduced: Linear hits with a broken usage file are saved and sent,
# and the window moves only with them.
cat >"$td/linear.json" <<'J'
{"data":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
 {"identifier":"ZOE-9","createdAt":"2026-12-27T12:30:00Z","state":{"name":"Backlog"},"labels":{"nodes":[]},"comments":{"nodes":[]}}]}}}
J
echo '[]' >"$td/usage.json"
WATCH_NOW=2026-12-27T13:00 W add lin4 --note "linear-updates ZOE" at 2026-12-27T13:00 >/dev/null
WATCH_NOW=2026-12-27T13:00 expect "Linear hit with a broken usage file" 0 T
last_prompt
has "hit sent" 'ZOE-9 new Backlog'
check "$(state "[e['detail'] for e in s['events'] if e['id']=='lin4@2026-12-27T13:00'][0]")" "ZOE-9 new Backlog" "hit saved as an event"
check "$(cat "$td/linear-poller-last")" 2026-12-27T13:00:00Z "window advanced with the saved hit"
W ack lin4@2026-12-27T13:00 >/dev/null
usage 10 2026-12-28T17:40:00.000Z 20 2027-01-02T01:00:00.000Z

# A watch that breaks (a bad cron in the file) doesn't stop the others.
python3 - "$f" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
s["watches"]["broken"] = {"kind": "cron", "cron": "nonsense", "notify": "main", "status": "active", "created": "2026-12-27T13:00"}
json.dump(s, open(sys.argv[1], "w"))
PY
W add fine cmd true >/dev/null
WATCH_NOW=2026-12-27T13:30 expect "tick with a broken watch" 0 T
check "$(state "s['watches']['fine']['status']")" done "other watches still polled"
check "$(state "'last_error' in s['watches']['broken']")" True "the broken watch records its error"
W remove broken >/dev/null; W ack fine@2026-12-27T13:30 >/dev/null

# --- tick: give up after 3 dispatches, and tell the supervisor once -----------------------------
n=$(spawns)
W add never --notify ghost cmd true >/dev/null
for m in 00 15 30; do WATCH_NOW=2026-12-27T14:$m T >/dev/null; done
check "$(spawns)" $((n + 3)) "three dispatches of an unacked event"
WATCH_NOW=2026-12-27T14:45 expect "fourth try" 0 T
has "give-up logged as an error" 'ERROR: gave up on never@2026-12-27T14:00 (for ghost) after 3 dispatches'
check "$(state "[e['delivered'] for e in s['events'] if e['id']=='never@2026-12-27T14:00'][0]")" True "given-up event no longer due"
check "$(spawns)" $((n + 4)) "the notice goes out instead"
last_prompt
has "notice to Supervisor" 'to: Supervisor'
has "notice names the event and its target" 'never@2026-12-27T14:00 for ghost: watch never success'
hasnt "the event itself isn't resent" 'to: ghost'
for m in 15:00 15:15; do WATCH_NOW=2026-12-27T$m T >/dev/null; done
WATCH_NOW=2026-12-27T15:30 expect "the notice's fourth try" 0 T
has "an unacked notice is only logged" 'the undeliverable notice itself'
check "$(spawns)" $((n + 6)) "the notice is retried like any event"
WATCH_NOW=2026-12-27T15:45 T >/dev/null
check "$(spawns)" $((n + 6)) "an unacked notice isn't escalated again"
check "$(state "len([e for e in s['events'] if e['kind']=='undeliverable' and 'never@' in e['detail']])")" 1 "one notice"
check "$(state "[e.get('gave_up') for e in s['events'] if e['id']=='undeliverable@2026-12-27T14:45'][0]")" 2026-12-27T15:30 "the notice given up at its fourth try"

# --- tick: the lock is free during network calls, and an ack made meanwhile sticks --------------
touch "$td/claude_slow"
W add slow1 cmd true >/dev/null
WATCH_NOW=2026-12-27T16:00 T >"$scratch/tick_out" 2>&1 & tick_pid=$!
# The event is saved before dispatch; the fake claude then takes 3 s to spawn.
until grep -q 'slow1@2026-12-27T16:00' "$f" 2>/dev/null; do sleep 0.1; done
W add during cmd true >/dev/null 2>&1
W ack slow1@2026-12-27T16:00 >/dev/null
if kill -0 "$tick_pid" 2>/dev/null; then pass "add and ack ran while tick was spawning"; else fail "add waited for the tick"; fi
wait "$tick_pid"
rm "$td/claude_slow"
check "$(state "[e['delivered'] for e in s['events'] if e['id']=='slow1@2026-12-27T16:00'][0]")" True "ack during dispatch kept"
check "$(state "[e['dispatches'] for e in s['events'] if e['id']=='slow1@2026-12-27T16:00'][0]")" 1 "dispatch recorded too"
check "$(state "'during' in s['watches']")" True "watch added during the tick kept"

[ "$failures" -eq 0 ] && { echo "all passed"; exit 0; } || { echo "$failures failed"; exit 1; }
