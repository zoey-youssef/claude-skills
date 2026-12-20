#!/usr/bin/env python3
"""Watches the supervisor waits on (~/code/.supervisor/watches.json), checked by a launchd job.

Usage:
  watch.py [-f FILE] add <id> [--notify NAME] [--note TEXT] ci <owner/repo> <sha>   # a short sha is expanded via gh
  watch.py [-f FILE] add <id> [--notify NAME] [--note TEXT] [--timeout-min N] cmd <shell command>
  watch.py [-f FILE] add <id> [--notify NAME] [--note TEXT] cron '<m h dom mon dow>'
  watch.py [-f FILE] add <id> [--notify NAME] [--note TEXT] at <YYYY-MM-DDTHH:MM>
  watch.py [-f FILE] list
  watch.py [-f FILE] show <id>
  watch.py [-f FILE] remove <id>
  watch.py [-f FILE] tick [--usage FILE]     # the launchd job's pass: poll, gate, deliver
  watch.py [-f FILE] poll                    # one pass over every watch, printing new events
  watch.py [-f FILE] wait [--interval 180]   # poll until there are undelivered events (manual use)
  watch.py [-f FILE] ack <event id> [...]    # these events have been delivered
  watch.py [-f FILE] await <id> [--interval 30]  # a worker waits for one watch (file only)

Kinds:
  ci    done when GitHub has at least one run for the commit and every one has completed;
        the result lists each run's conclusion and its failed jobs. gh errors are retried on
        the next pass (they're usually the secondary rate limit), and reported as `unknown`
        after 5 in a row.
  cmd   done when the command exits 0 (run with `sh -c`, 60 s limit per pass), or `timeout`
        after --timeout-min minutes.
  cron  recurring, local time, standard 5 fields (numbers, `*`, lists, ranges, `/` steps;
        day of week 0-7 with 0 and 7 Sunday). Fires once per matching minute, never more than
        once per pass; it never expires.
  at    one-shot at a local time.

tick (install_watch_job.sh runs it every 180 s) is the only regular poller, so only one process
talks to GitHub, and it spends no Claude tokens unless there is something to deliver:
1. poll every watch, as `poll` does;
2. gate `linear-updates <team>` events (a cron watch's note) in Python: one GraphQL query to
   Linear for the team's issues updated since `linear-poller-last` (next to the watches file;
   20 minutes back if it's missing), with the API key from the login keychain
   (`security find-generic-password -s linear-api-key -a supervisor -w`; never logged). Hits
   are the user's activity: comments not starting `Supervisor:`, `Duet:` or `Worker `, new
   issues without the `Supervisor` label, and `to-read` or `decision` issues in Todo or
   Canceled, one line each (`<id> <comment|new|status> <status>`, no text). No hits: the event
   is acked. The window advances only after a good check; an error (no key, the API) is
   delivered as an `error` event at most once an hour, and acked silently in between;
3. the usage limit, from `usage.json` next to the watches file (the supervisor's mod writes
   it): while a window at 95 % or more hasn't reset, nothing is dispatched. Two minutes after
   the latest such reset, it queues one `usage-limit` event telling the supervisor to resume;
4. deliver: a script can't message a session, so tick starts one short Haiku `deliverer`
   session (`claude --agent deliverer --model haiku --permission-mode auto -n deliver-<time>
   --bg`, in the watches file's directory) with every due event, one message per target
   (`main` is the session named `Supervisor`; events with an `od-answers <url>` note go alone,
   since the deliverer gates them on the artifact's answers). The deliverer sends them and
   acks them; events stay undelivered until acked. Only one delivery session at a time: a busy
   `deliver-*` session younger than 15 minutes blocks dispatch, an idle or older one is stopped
   and removed (on the next tick too, so finished ones don't linger; `claude agents` is asked
   only while one may be listed). An unacked event is sent again 15 minutes after its last
   dispatch; after 3 dispatches tick gives up on it (an `ERROR: gave up` log line) and sends
   the supervisor one `undeliverable` notice naming it (a notice that is never acked is only
   logged).
Each stage runs on its own: a failure is logged (`ERROR in <stage>`) and the others still run,
a broken usage file counts as a missing one, and any failure of the Linear check is an `error`
event. The network calls run without the lock: tick reads the file, works on a copy, and
merges what it changed (watch results, new events, gating and dispatch fields, its `job`
state) under the lock, keeping watches added or removed and events acked meanwhile. New events
are saved before the deliverer starts, and `linear-poller-last` moves only after the hits are
saved.
WATCH_NOW (YYYY-MM-DDTHH:MM, local), WATCH_CLAUDE, WATCH_SECURITY and WATCH_LINEAR_URL swap in
a fixed clock and fakes for test_watch.sh.

Done and one-shot watches stay, with their result, until `remove`, so `await` and `show` can
read them. `add` refuses an id that exists. Edits hold an exclusive lock on `.<name>.lock` next
to the file and replace it atomically, like ledger.py.

Exit codes: 0 ok; 1 usage or unknown id; for `await`, the watch's own outcome: 0 success,
3 failure, timeout or unknown.
"""

import argparse
import contextlib
import copy
import datetime as dt
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
import urllib.error
import urllib.request

DEFAULT_FILE = os.path.expanduser("~/code/.supervisor/watches.json")
GH_ERRORS_BEFORE_UNKNOWN = 5


def die(msg):
    print(f"watch.py: {msg}", file=sys.stderr)
    sys.exit(1)


@contextlib.contextmanager
def locked(path):
    path = os.path.realpath(path)
    lock = os.path.join(os.path.dirname(path), "." + os.path.basename(path) + ".lock")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(lock, "a") as lf:
        fcntl.flock(lf, fcntl.LOCK_EX)
        state = {"watches": {}, "events": []}
        if os.path.exists(path) and os.path.getsize(path):
            with open(path) as f:
                state = json.load(f)
        before = json.dumps(state, sort_keys=True)
        yield state
        if json.dumps(state, sort_keys=True) != before:
            fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".watches.")
            with os.fdopen(fd, "w") as f:
                json.dump(state, f, indent=1, sort_keys=True)
                f.write("\n")
            os.replace(tmp, path)


def read(path):
    with locked(path) as state:
        return json.loads(json.dumps(state))


def now():
    # WATCH_NOW (YYYY-MM-DDTHH:MM) pins the clock, for test_watch.sh.
    if os.environ.get("WATCH_NOW"):
        return dt.datetime.fromisoformat(os.environ["WATCH_NOW"])
    return dt.datetime.now().replace(second=0, microsecond=0)


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M")


# --- cron -----------------------------------------------------------------------------------

FIELDS = [(0, 59), (0, 23), (1, 31), (1, 12), (0, 7)]


def parse_field(text, lo, hi):
    values = set()
    for part in text.split(","):
        step = 1
        if "/" in part:
            part, s = part.split("/", 1)
            step = int(s)
            if step < 1:
                raise ValueError(f"bad step in {text!r}")
        if part == "*":
            a, b = lo, hi
        elif "-" in part:
            a, b = (int(x) for x in part.split("-", 1))
        else:
            a = int(part)
            b = hi if step > 1 else a
        if not (lo <= a <= b <= hi):
            raise ValueError(f"{text!r} is outside {lo}-{hi}")
        values.update(range(a, b + 1, step))
    return values


def parse_cron(expr):
    parts = expr.split()
    if len(parts) != 5:
        raise ValueError("a cron expression has 5 fields")
    sets = [parse_field(p, lo, hi) for p, (lo, hi) in zip(parts, FIELDS)]
    if 7 in sets[4]:
        sets[4].add(0)
    # Like cron: with both day fields restricted, either may match.
    restricted = (parts[2] != "*", parts[4] != "*")
    return sets, restricted


def cron_matches(expr, t):
    (mins, hours, doms, mons, dows), (dom_r, dow_r) = parse_cron(expr)
    if t.minute not in mins or t.hour not in hours or t.month not in mons:
        return False
    dom_ok, dow_ok = t.day in doms, (t.isoweekday() % 7) in dows
    if dom_r and dow_r:
        return dom_ok or dow_ok
    return dom_ok and dow_ok


def last_cron_match(expr, after, upto):
    """The latest matching minute in (after, upto], or None. Scans at most 8 days back."""
    t = upto
    stop = max(after, upto - dt.timedelta(days=8))
    while t > stop:
        if cron_matches(expr, t):
            return t
        t -= dt.timedelta(minutes=1)
    return None


# --- checks ---------------------------------------------------------------------------------


def gh_json(args):
    out = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        lines = (out.stderr or out.stdout).strip().splitlines()
        raise RuntimeError(lines[-1] if lines else f"gh exited {out.returncode}")
    return json.loads(out.stdout or "null")


def check_ci(w):
    repo, sha = w["repo"], w["sha"]
    runs = gh_json(["run", "list", "-R", repo, "--commit", sha, "--json",
                    "databaseId,name,status,conclusion,url"])
    if not runs or any(r["status"] != "completed" for r in runs):
        return None
    lines, ok = [], True
    for r in runs:
        line = f"{r['name']} {r['databaseId']}: {r['conclusion']} {r['url']}"
        if r["conclusion"] not in ("success", "skipped", "neutral"):
            ok = False
            jobs = gh_json(["run", "view", str(r["databaseId"]), "-R", repo, "--json", "jobs"])
            failed = [j["name"] for j in (jobs or {}).get("jobs", [])
                      if j.get("conclusion") not in ("success", "skipped", "neutral", None)]
            if failed:
                line += "; jobs not green: " + ", ".join(failed)
        lines.append(line)
    return ("success" if ok else "failure"), "\n".join(lines)


def check_cmd(w, t):
    try:
        out = subprocess.run(["sh", "-c", w["cmd"]], capture_output=True, text=True, timeout=60)
        if out.returncode == 0:
            return "success", out.stdout.strip()[-2000:]
    except subprocess.TimeoutExpired:
        pass
    if w.get("timeout_min"):
        started = dt.datetime.fromisoformat(w["created"])
        if t >= started + dt.timedelta(minutes=w["timeout_min"]):
            return "timeout", f"not done after {w['timeout_min']} min"
    return None


def poll(state, t=None):
    """One pass. Appends events to state['events'] and returns the new ones."""
    t = t or now()
    new = []

    def event(wid, w, outcome, detail):
        e = {"id": f"{wid}@{iso(t)}", "watch": wid, "kind": w["kind"], "notify": w["notify"],
             "note": w.get("note", ""), "outcome": outcome, "detail": detail, "at": iso(t),
             "delivered": False}
        state["events"].append(e)
        new.append(e)

    for wid, w in sorted(state["watches"].items()):
        if w.get("status") == "done":
            continue
        try:
            poll_one(wid, w, t, event)
        except Exception as err:  # one broken watch mustn't stop the others
            w["last_error"] = f"{type(err).__name__}: {err}"
            print(f"watch.py: watch {wid}: {w['last_error']}", file=sys.stderr)
    # Keep the log short: delivered events older than a week go.
    prune(state, t)
    return new


def prune(state, t):
    cutoff = iso(t - dt.timedelta(days=7))
    state["events"] = [e for e in state["events"] if not e["delivered"] or e["at"] >= cutoff]


def poll_one(wid, w, t, event):
    kind = w["kind"]
    if kind == "cron":
        after = dt.datetime.fromisoformat(w.get("last_check") or w["created"])
        hit = last_cron_match(w["cron"], after, t)
        w["last_check"] = iso(max(after, t))  # a clock step back never refires a match
        if hit:
            w["last_fired"] = iso(hit)
            event(wid, w, "fired", f"scheduled {w['cron']}, matched {iso(hit)}")
        return
    result = None
    if kind == "at":
        if t >= dt.datetime.fromisoformat(w["at"]):
            result = ("fired", f"due {w['at']}")
    elif kind == "cmd":
        result = check_cmd(w, t)
    elif kind == "ci":
        try:
            result = check_ci(w)
            w["errors"] = 0
        except (RuntimeError, subprocess.TimeoutExpired, json.JSONDecodeError) as err:
            w["errors"] = w.get("errors", 0) + 1
            w["last_error"] = str(err)
            if w["errors"] >= GH_ERRORS_BEFORE_UNKNOWN:
                result = ("unknown", f"gh failed {w['errors']} times in a row: {err}")
    if result:
        w["status"], w["outcome"], w["result"], w["done_at"] = "done", result[0], result[1], iso(t)
        event(wid, w, *result)


# --- tick: the launchd job ------------------------------------------------------------------

DELIVERY_RETRY = dt.timedelta(minutes=15)
MAX_DISPATCHES = 3
LINEAR_ERROR_EVERY = dt.timedelta(hours=1)
LINEAR_URL = "https://api.linear.app/graphql"
LINEAR_WINDOW_DEFAULT = dt.timedelta(minutes=20)
AGENT_SIGNATURES = ("Supervisor:", "Duet:", "Worker ")
LIMIT_THRESHOLD = 95
LIMIT_GRACE = dt.timedelta(seconds=120)


def log(msg):
    print(f"{dt.datetime.now().strftime('%Y-%m-%dT%H:%M:%S')} watch.py tick: {msg}", flush=True)


def tool(name):
    """WATCH_CLAUDE and WATCH_SECURITY swap in fakes for test_watch.sh."""
    override = os.environ.get("WATCH_" + name.upper())
    if override:
        return override
    found = shutil.which(name)
    if found:
        return found
    return {"claude": os.path.expanduser("~/.local/bin/claude"),
            "security": "/usr/bin/security"}[name]


def utc(t):
    """A naive local time as an aware UTC one."""
    return t.astimezone(dt.timezone.utc)


def parse_utc(s):
    return dt.datetime.fromisoformat(s.strip().replace("Z", "+00:00"))


def zulu(t):
    return utc(t).strftime("%Y-%m-%dT%H:%M:%SZ")


# Linear: the same filters the retired poller agent applied, as one GraphQL query per page.

LINEAR_QUERY = """query($team: String!, $since: DateTimeOrDuration!, $after: String) {
  issues(first: 100, after: $after,
         filter: {team: {key: {eq: $team}}, updatedAt: {gte: $since}}) {
    pageInfo { hasNextPage endCursor }
    nodes {
      identifier createdAt
      state { name }
      labels { nodes { name } }
      comments(first: 100, filter: {createdAt: {gt: $since}}) { nodes { body createdAt } }
    }
  }
}"""


def linear_key():
    """The API key, from the login keychain. Never printed or logged."""
    try:
        out = subprocess.run([tool("security"), "find-generic-password", "-s", "linear-api-key",
                              "-a", "supervisor", "-w"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as err:
        raise RuntimeError(f"can't run security: {err}")
    key = out.stdout.strip()
    if out.returncode != 0 or not key:
        raise RuntimeError("no Linear API key in the keychain (store it with "
                           "security add-generic-password -s linear-api-key -a supervisor -w)")
    return key


def linear_post(key, variables):
    body = json.dumps({"query": LINEAR_QUERY, "variables": variables}).encode()
    req = urllib.request.Request(os.environ.get("WATCH_LINEAR_URL", LINEAR_URL), data=body,
                                 headers={"Authorization": key, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            reply = json.load(r)
    except urllib.error.HTTPError as err:
        text = err.read().decode(errors="replace").strip().replace("\n", " ")
        raise RuntimeError(f"Linear API HTTP {err.code}: {text[:200]}")
    except (urllib.error.URLError, OSError, ValueError) as err:
        raise RuntimeError(f"Linear API unreachable: {err}")
    if reply.get("errors"):
        msgs = "; ".join(e.get("message", "?") for e in reply["errors"])
        raise RuntimeError(f"Linear API error: {msgs[:300]}")
    try:
        return reply["data"]["issues"]
    except (KeyError, TypeError) as err:
        raise RuntimeError(f"Linear API reply has no data.issues ({type(err).__name__}: {err})")


def linear_hits(team, since):
    """The user's activity in `team` since `since` (aware UTC), one line per hit."""
    key = linear_key()
    since_s = since.strftime("%Y-%m-%dT%H:%M:%SZ")
    hits, after = [], None
    while True:
        page = linear_post(key, {"team": team, "since": since_s, "after": after})
        try:
            hits += page_hits(page, since)
            if not page["pageInfo"]["hasNextPage"]:
                break
            after = page["pageInfo"]["endCursor"]
        except (KeyError, TypeError, AttributeError, ValueError) as err:
            raise RuntimeError(f"Linear API reply has an unexpected shape ({type(err).__name__}: {err})")
    return list(dict.fromkeys(hits))


def page_hits(page, since):
    hits = []
    for i in page["nodes"]:
        labels = {lab["name"] for lab in i["labels"]["nodes"]}
        status = i["state"]["name"]
        for c in i["comments"]["nodes"]:
            if parse_utc(c["createdAt"]) > since and not c["body"].startswith(AGENT_SIGNATURES):
                hits.append(f"{i['identifier']} comment {status}")
        if parse_utc(i["createdAt"]) > since and "Supervisor" not in labels:
            hits.append(f"{i['identifier']} new {status}")
        if labels & {"to-read", "decision"} and status in ("Todo", "Canceled"):
            hits.append(f"{i['identifier']} status {status}")
    return hits


def gate_linear(state, job, t, last_file):
    """Fill in or drop each undelivered `linear-updates <team>` event. Returns the time to write
    to `last_file` once the events are saved (None when no check succeeded), so a crash before
    the save can't move the window past hits that were never recorded."""
    advance = None
    for e in state["events"]:
        if e["delivered"] or e.get("gated") or not e["note"].startswith("linear-updates "):
            continue
        e["gated"] = True
        started = utc(t)  # noted before the calls, so the next window starts here
        try:
            parts = e["note"].split()
            if len(parts) < 2 or not parts[1].rstrip(":"):
                raise RuntimeError(f"no team in the note {e['note']!r}")
            try:
                with open(last_file) as f:
                    since = parse_utc(f.read())
            except (OSError, ValueError):
                since = started - LINEAR_WINDOW_DEFAULT
            hits = linear_hits(parts[1].rstrip(":"), since)
        except Exception as err:  # every failure is an error event, never a crash
            err = err if isinstance(err, RuntimeError) else f"{type(err).__name__}: {err}"
            log(f"linear check failed: {err}")
            last = job.get("linear_error_at")
            if last and t - dt.datetime.fromisoformat(last) < LINEAR_ERROR_EVERY:
                e["delivered"], e["detail"] = True, f"not sent (an error was sent within the hour): {err}"
                continue
            job["linear_error_at"] = iso(t)
            e["outcome"], e["detail"] = "error", f"linear check failed: {err}"
            continue
        advance = zulu(started)
        if hits:
            e["detail"] = "\n".join(hits)
        else:
            e["delivered"], e["detail"] = True, "no hits"
    return advance


# The usage limit: hold deliveries during it, and wake the supervisor after it resets.


def check_limit(state, job, t, usage_path):
    """Returns True while a limited window hasn't reset. Adds a wake event after a reset."""
    lim = job.setdefault("limit", {})
    now_u, held, pending = utc(t), False, lim.get("pending")
    try:
        with open(usage_path) as f:
            usage = json.load(f)
        windows = []
        for window in ("session", "week"):
            w = usage.get(window) or {}
            pct, reset = w.get("percentUsed"), w.get("resetsAt")
            if pct is None or reset is None:
                continue
            windows.append((float(pct), reset, parse_utc(reset)))
    except (OSError, ValueError, TypeError, AttributeError) as err:
        # Like a missing file: deliveries go on, the wake-up waits for a readable one.
        log(f"can't read the usage file: {type(err).__name__}: {err}")
        return False
    for pct, reset, reset_t in windows:
        if pct < LIMIT_THRESHOLD:
            continue
        if reset_t > now_u:
            held = True
        if reset == lim.get("woken"):
            continue
        # The latest reset wins, so a week limit isn't woken at a session reset.
        if pending is None or reset_t > parse_utc(pending):
            pending = reset
    lim["pending"] = pending
    if pending and now_u - parse_utc(pending) >= LIMIT_GRACE:
        note = (f"Usage limit reset at {pending}: resume. Re-run whatever the limit cut off and "
                "wake stalled workers (ledger rows at stalled, and any worker whose last turn "
                "ended on the limit).")
        state["events"].append({
            "id": f"usage-limit@{iso(t)}", "watch": "usage-limit", "kind": "limit",
            "notify": "main", "note": "", "outcome": "reset", "detail": note, "at": iso(t),
            "delivered": False})
        lim.update(woken=pending, pending=None, wokenAt=iso(t))
        log(f"limit reset at {pending}: queued the wake-up")
    return held


# Delivery: a script can't message a session, so a short Haiku `deliverer` session does it.


def message_text(e):
    if e["kind"] == "limit":
        return e["detail"]
    head = f"watch {e['watch']} {e['outcome']}" + (f": {e['note']}" if e["note"] else "")
    return f"{head}\n{e['detail']}" if e["detail"] else head


def batch_prompt(events, file):
    """One message per target (events for the same target share it); answer-gated ones alone."""
    groups, order = {}, []
    for e in events:
        target = "Supervisor" if e["notify"] == "main" else e["notify"]
        m = re.match(r"od-answers (\S+)", e["note"])
        key = (target, e["id"]) if m else (target, None)
        if key not in groups:
            groups[key] = {"to": target, "gate": m.group(1) if m else None, "events": []}
            order.append(key)
        groups[key]["events"].append(e)
    ack = f"python3 {os.path.abspath(__file__)} -f {os.path.abspath(file)} ack"
    parts = [f"Deliver these {len(order)} message(s) as your agent instructions say."]
    for n, key in enumerate(order, 1):
        g = groups[key]
        parts.append(f"\n### Message {n}\nto: {g['to']}\n"
                     + (f"gate: od-answers {g['gate']}\n" if g["gate"] else "")
                     + f"ack: {ack} {' '.join(e['id'] for e in g['events'])}\n"
                     + "text:\n<<<\n" + "\n\n".join(message_text(e) for e in g["events"]) + "\n>>>")
    return "\n".join(parts)


def deliverers(claude):
    out = subprocess.run([claude, "agents", "--json"], capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        lines = (out.stderr or out.stdout).strip().splitlines()
        raise RuntimeError(f"claude agents failed: {lines[-1] if lines else out.returncode}")
    return [a for a in json.loads(out.stdout or "[]") if (a.get("name") or "").startswith("deliver-")]


def sweep(claude, t):
    """Stops and removes finished delivery sessions. True while one is busy and under 15 min."""
    busy = False
    now_ms = utc(t).timestamp() * 1000
    for s in deliverers(claude):
        young = now_ms - s.get("startedAt", 0) < DELIVERY_RETRY.total_seconds() * 1000
        if s.get("status") == "busy" and young:
            busy = True
            continue
        # Idle means its turn ended (done or stuck); past 15 min, a busy one is stuck too.
        log(f"stopping delivery session {s.get('name')} ({s.get('status')})")
        for verb in ("stop", "rm"):
            subprocess.run([claude, verb, s["id"]], capture_output=True, timeout=60)
    return busy


def due_events(state, t):
    return [e for e in state["events"] if not e["delivered"] and (
        not e.get("dispatched_at")
        or t - dt.datetime.fromisoformat(e["dispatched_at"]) >= DELIVERY_RETRY)]


def give_up(state, t):
    """Stops re-sending an event after MAX_DISPATCHES, and tells the supervisor once."""
    dead = [e for e in due_events(state, t) if e.get("dispatches", 0) >= MAX_DISPATCHES]
    if not dead:
        return
    for e in dead:
        e["delivered"], e["gave_up"] = True, iso(t)
        log(f"ERROR: gave up on {e['id']} (for {e['notify']}) after {e['dispatches']} dispatches")
    notices = [e for e in dead if e["kind"] == "undeliverable"]
    others = [e for e in dead if e["kind"] != "undeliverable"]
    if notices:  # the notice itself couldn't be delivered: the log is all that's left
        log("ERROR: the undeliverable notice itself wasn't acked; see the lines above")
    if others:
        lines = [f"- {e['id']} for {'Supervisor' if e['notify'] == 'main' else e['notify']}: "
                 f"{message_text(e).splitlines()[0]}" for e in others]
        state["events"].append({
            "id": f"undeliverable@{iso(t)}", "watch": "undeliverable", "kind": "undeliverable",
            "notify": "main", "note": "", "outcome": "gave-up", "at": iso(t), "delivered": False,
            "detail": (f"The watch job gave up on {len(others)} event(s) after {MAX_DISPATCHES} "
                       "deliveries without an ack (see ~/code/.supervisor/watch-job.log and "
                       "`claude logs` of the deliver-* sessions):\n" + "\n".join(lines))})


def dispatch(state, job, t, file, held):
    """Starts a delivery session for the due events. Runs without the lock; its changes to
    `state` (dispatched_at, dispatches, job) are merged afterwards."""
    due = due_events(state, t)
    if not due and not job.get("delivery_open"):
        return
    if due and held:
        log(f"{len(due)} event(s) held until the usage limit resets")
        return
    claude = tool("claude")
    try:
        busy = sweep(claude, t)
    except (RuntimeError, OSError, ValueError, subprocess.TimeoutExpired) as err:
        log(f"not dispatching: {err}")
        return
    # Only ask `claude agents` again while a delivery session may still be listed.
    job["delivery_open"] = busy
    if busy or not due:
        return
    name = "deliver-" + t.strftime("%m%d-%H%M")
    cmd = [claude, "--agent", "deliverer", "--model", "haiku", "--permission-mode", "auto",
           "-n", name, "--bg", batch_prompt(due, file)]
    try:
        out = subprocess.run(cmd, cwd=os.path.dirname(os.path.abspath(file)),
                             capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as err:
        log(f"can't start {name}: {err}")
        return
    if out.returncode != 0:
        log(f"can't start {name}: exit {out.returncode}: {(out.stderr or out.stdout).strip()[-300:]}")
        return
    job["delivery_open"] = True
    for e in due:
        e["dispatched_at"] = iso(t)
        e["dispatches"] = e.get("dispatches", 0) + 1
    log(f"{name} delivers " + " ".join(e["id"] for e in due))


EVENT_FIELDS = ("gated", "detail", "outcome", "dispatched_at", "dispatches", "gave_up")


def merge(file, base, mine, t):
    """Saves what tick changed (`mine`, computed from `base` without the lock) into the file as
    it is now, keeping what others did meanwhile: added or removed watches, acks. Returns the
    merged state."""
    with locked(file) as cur:
        for wid, w in mine["watches"].items():
            # A watch someone removed or replaced while we worked keeps their version.
            if wid in cur["watches"] and cur["watches"][wid] == base["watches"].get(wid):
                cur["watches"][wid] = w
        by_id = {e["id"]: e for e in cur["events"]}
        base_ids = {e["id"] for e in base["events"]}
        for e in mine["events"]:
            if e["id"] in by_id:
                c = by_id[e["id"]]
                for k in EVENT_FIELDS:
                    if k in e:
                        c[k] = e[k]
                c["delivered"] = c["delivered"] or e["delivered"]
            elif e["id"] not in base_ids:
                cur["events"].append(e)
        cur["job"] = mine.get("job", {})
        prune(cur, t)
        return copy.deepcopy(cur)


def stage(name, fn, *args):
    """Runs one stage of tick; a failure is logged and the other stages still run."""
    try:
        return fn(*args)
    except Exception:
        log(f"ERROR in {name}:\n" + traceback.format_exc().rstrip())
        return None


def tick(file, usage_path):
    """One pass. Network calls (gh, Linear, claude) run without the lock, so workers' `add`,
    `ack` and `await` never wait on them; the results are merged under it."""
    t = now()
    base = read(file)
    state = copy.deepcopy(base)
    job = state.setdefault("job", {})
    last_file = os.path.join(os.path.dirname(os.path.abspath(file)), "linear-poller-last")
    stage("poll", poll, state, t)
    advance = stage("linear gate", gate_linear, state, job, t, last_file)
    held = stage("usage limit", check_limit, state, job, t, usage_path)
    stage("give up", give_up, state, t)
    # Saved before dispatch, so the deliverer can ack every event it is given.
    state = merge(file, base, state, t)
    if advance:
        with open(last_file, "w") as f:
            f.write(advance + "\n")
    base = copy.deepcopy(state)
    stage("dispatch", dispatch, state, state.setdefault("job", {}), t, file, bool(held))
    merge(file, base, state, t)


# --- commands -------------------------------------------------------------------------------


def full_sha(repo, sha):
    """A short sha never matches `gh run list --commit`, so expand it to the full 40 characters."""
    if re.fullmatch(r"[0-9a-f]{40}", sha):
        return sha
    if not re.fullmatch(r"[0-9a-fA-F]{7,39}", sha):
        die(f"{sha!r} is not a commit sha")
    out = subprocess.run(["gh", "api", f"repos/{repo}/commits/{sha}", "-q", ".sha"],
                         capture_output=True, text=True, timeout=60)
    full = out.stdout.strip()
    if out.returncode != 0 or not re.fullmatch(r"[0-9a-f]{40}", full):
        err = (out.stderr or out.stdout).strip().splitlines()
        die(f"can't resolve {sha!r} in {repo} to a full sha (unknown or ambiguous): "
            f"{err[-1] if err else 'no output'}")
    return full


def cmd_add(args):
    w = {"kind": args.kind, "notify": args.notify, "note": args.note or "", "status": "active",
         "created": iso(now())}
    rest = args.spec
    if args.kind == "ci":
        if len(rest) != 2 or "/" not in rest[0] or len(rest[1]) < 7:
            die("ci takes <owner/repo> <sha>")
        w["repo"], w["sha"] = rest
        w["sha"] = full_sha(*rest)
    elif args.kind == "cmd":
        if not rest:
            die("cmd takes a shell command")
        w["cmd"] = " ".join(rest)
        if args.timeout_min:
            w["timeout_min"] = args.timeout_min
    elif args.kind == "cron":
        w["cron"] = " ".join(rest)
        try:
            parse_cron(w["cron"])
        except ValueError as err:
            die(f"cron: {err}")
    elif args.kind == "at":
        try:
            w["at"] = iso(dt.datetime.fromisoformat(" ".join(rest)))
        except ValueError:
            die("at takes YYYY-MM-DDTHH:MM (local time)")
    with locked(args.file) as state:
        if args.id in state["watches"]:
            die(f"watch {args.id!r} exists (remove it first)")
        state["watches"][args.id] = w
    print(f"added {args.id}")


def fmt(wid, w):
    spec = {"ci": lambda: f"{w.get('repo')} {w.get('sha', '')[:12]}", "cmd": lambda: w.get("cmd"),
            "cron": lambda: w.get("cron"), "at": lambda: w.get("at")}[w["kind"]]()
    tail = f" -> {w['outcome']} at {w['done_at']}" if w.get("status") == "done" else ""
    return f"{wid}\t{w['kind']}\t{w['status']}{tail}\tnotify={w['notify']}\t{spec}\t{w.get('note', '')}"


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-f", "--file", default=DEFAULT_FILE)
    sub = p.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("add")
    a.add_argument("id")
    a.add_argument("--notify", default="main")
    a.add_argument("--note")
    a.add_argument("--timeout-min", type=int)
    a.add_argument("kind", choices=["ci", "cmd", "cron", "at"])
    a.add_argument("spec", nargs=argparse.REMAINDER)
    sub.add_parser("list")
    for name in ("show", "remove"):
        sub.add_parser(name).add_argument("id")
    sub.add_parser("poll")
    tk = sub.add_parser("tick")
    tk.add_argument("--usage", help="usage file (default: usage.json next to the watches file)")
    w = sub.add_parser("wait")
    w.add_argument("--interval", type=int, default=180)
    k = sub.add_parser("ack")
    k.add_argument("events", nargs="+")
    aw = sub.add_parser("await")
    aw.add_argument("id")
    aw.add_argument("--interval", type=int, default=30)
    args = p.parse_args()

    if args.cmd == "add":
        cmd_add(args)
    elif args.cmd == "list":
        st = read(args.file)
        for wid, wt in sorted(st["watches"].items()):
            print(fmt(wid, wt))
        pending = [e["id"] for e in st["events"] if not e["delivered"]]
        if pending:
            print("undelivered events: " + " ".join(pending))
    elif args.cmd == "show":
        st = read(args.file)
        if args.id not in st["watches"]:
            die(f"no watch {args.id!r}")
        print(json.dumps(st["watches"][args.id], indent=1, sort_keys=True))
    elif args.cmd == "remove":
        with locked(args.file) as st:
            if st["watches"].pop(args.id, None) is None:
                die(f"no watch {args.id!r}")
        print(f"removed {args.id}")
    elif args.cmd == "poll":
        with locked(args.file) as st:
            new = poll(st)
        for e in new:
            print(json.dumps(e, sort_keys=True))
    elif args.cmd == "tick":
        usage = args.usage or os.path.join(os.path.dirname(os.path.abspath(args.file)), "usage.json")
        tick(args.file, usage)
    elif args.cmd == "wait":
        while True:
            with locked(args.file) as st:
                poll(st)
                pending = [e for e in st["events"] if not e["delivered"]]
            if pending:
                for e in pending:
                    print(json.dumps(e, sort_keys=True))
                return
            time.sleep(args.interval)
    elif args.cmd == "ack":
        with locked(args.file) as st:
            ids = set(args.events)
            known = {e["id"] for e in st["events"]}
            missing = ids - known
            if missing:
                die("no event " + ", ".join(sorted(missing)))
            for e in st["events"]:
                if e["id"] in ids:
                    e["delivered"] = True
    elif args.cmd == "await":
        while True:
            wt = read(args.file)["watches"].get(args.id)
            if wt is None:
                die(f"no watch {args.id!r}")
            if wt.get("status") == "done":
                print(f"{args.id}: {wt['outcome']}\n{wt['result']}")
                sys.exit(0 if wt["outcome"] in ("success", "fired") else 3)
            time.sleep(args.interval)


if __name__ == "__main__":
    main()
