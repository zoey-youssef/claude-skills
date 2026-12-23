#!/usr/bin/env python3
"""The approvals ledger: what the user approved, checkable by the worker who acts on it.

A worker that is told "the user approved this" by another session has only that session's
word. An entry here points at the user's own message in the supervisor's transcript, and
`check` goes and reads it there.

Usage:
  approval.py add <id> --for <worker> --what <text> (--repo <path> --sha <40 hex> | --path <path>)
                  --question <text> --words <text or -> [--at <time>] [--days N]
  approval.py check <id> --for <worker> (--repo <path> --sha <40 hex> | --path <path>)
  approval.py use   <id> --for <worker> (--repo <path> --sha <40 hex> | --path <path>)
  approval.py list [--all]

add    (the supervisor) finds the message and records it. --words is the user's whole message,
       not a part of it: "go ahead" is also part of "don't go ahead yet". `-` reads it from
       stdin (a quoted heredoc saves escaping). --question is a passage of the assistant's text
       that the message answered. --at (ISO time, local unless it has a zone) picks one when
       the same words were sent more than once. An entry lasts --days (default 7) from the
       message.
check  passes (exit 0) only if the entry is unused, unexpired and for exactly this worker and
       target, and a transcript of the supervisor has the message, sent at that time, with
       `origin.kind` "human" and the same words, and the question in assistant text that was
       complete before the message was sent. Then it prints, in full, the text with the
       question, everything the two wrote up to the answer, and every later message from the
       user. READ THEM: a script can't tell what a "yes" answers, or whether a later message
       takes it back.
use    is check, then marks the entry used. Run it right before the step, once.
list   shows the open entries; --all adds used and expired ones.

Exit codes: 0 passed, 1 not approved (the reason is on stderr), 2 wrong usage.

What it is not:
- A way past a permission check. It convinces a worker, not the check. A refused step goes to
  the supervisor (worker-rules, "When a permission check refuses a step").
- For merges to a default branch, deletions, spending or publishing. The supervisor does those
  itself, on the user's yes.
- Tamper-proof. Every session runs as the same account and could write this file or a
  transcript. It catches mistakes and hearsay, not an attacker.

What it can't see: an answer picked in a question dialog (recorded as a tool result, not as a
message), a message still on its way, and anything the user said outside the supervisor's chat.
Messages waiting in the supervisor's queue are printed, but the queue doesn't record who sent
them.

"Sent" is when the user sent the message, not when the supervisor got it. A queued message's
record has the delivery time as its timestamp and the send time in `sentAtMs`; without one it
can't back an approval. A suggestion the user accepted counts as their message.

The supervisor's transcripts are the files in ~/.claude/projects/-Users-<user>-code/ (sessions
started in ~/code) whose session is named Supervisor. One can pass 1 GB, so they're mapped and
bisected by time, never read whole. The entries are in ~/code/.supervisor/approvals.json,
edited under a lock and replaced atomically.
"""
import argparse
import collections
import contextlib
import datetime as dt
import fcntl
import glob
import json
import mmap
import os
import re
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from compaction_extract import session_title, text_of  # noqa: E402

LEDGER = os.path.expanduser("~/code/.supervisor/approvals.json")
PROJECT_DIR = os.path.expanduser(
    "~/.claude/projects/" + re.sub(r"[^A-Za-z0-9]", "-", os.path.expanduser("~/code")))
SESSION_NAME = "Supervisor"
DEFAULT_DAYS = 7
MAX_DAYS = 30
QUESTION_WINDOW = dt.timedelta(days=3)  # how long before the answer the question may be
# Records are nearly in time order: a message typed while the supervisor worked is written when
# it's delivered (30 min late has been seen). The bisection starts this much earlier.
DISORDER = dt.timedelta(days=1)
MIN_QUESTION = 20  # characters; a shorter passage could match anywhere
HUMAN = re.compile(rb'"kind"\s*:\s*"human"')
QUEUE = re.compile(rb'"type"\s*:\s*"queue-operation"')
ASSISTANT = re.compile(rb'"type"\s*:\s*"assistant"')
# Claude Code appends this to some messages; the user didn't type it.
SENT_AT = re.compile(r"\s*<system-reminder>\s*Message sent at [^<]*</system-reminder>\s*\Z")


# A message of the user's: when it was sent (None if that isn't recorded), the time to list it
# under (sent, or else recorded), its text, and the transcript it's in.
Message = collections.namedtuple("Message", "sent time text path")


class NotApproved(Exception):
    pass


def now():
    return dt.datetime.now(dt.timezone.utc)


def parse_time(s):
    t = dt.datetime.fromisoformat(s.replace("Z", "+00:00"))
    return t.astimezone(dt.timezone.utc)  # a time without a zone is local


def iso(t):
    return t.astimezone(dt.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def squash(s):
    return " ".join(s.split())


# --- reading a transcript ---

def record_at(mm, pos):
    """The JSON record on the line containing pos, and that line's offset."""
    start = mm.rfind(b"\n", 0, pos) + 1
    end = mm.find(b"\n", pos)
    try:
        d = json.loads(mm[start:end if end >= 0 else len(mm)])
    except ValueError:  # a line still being written, or a damaged one
        d = None
    return (d if isinstance(d, dict) else None), start


def time_of(d):
    try:
        return parse_time(d["timestamp"])
    except (KeyError, TypeError, ValueError, AttributeError):
        return None


def offset_before(mm, when):
    """A line offset with every record from `when` on after it (given DISORDER)."""
    when -= DISORDER
    lo, hi = 0, len(mm)  # lo is always a line start whose predecessors are all older
    while hi - lo > 1 << 16:
        mid = (lo + hi) // 2
        pos = mm.find(b"\n", mid, hi) + 1
        stamp = None
        while 0 < pos < hi:
            d, _ = record_at(mm, pos)
            stamp = time_of(d) if d else None
            nl = mm.find(b"\n", pos)
            if stamp or nl < 0:
                break
            pos = nl + 1
        if stamp and stamp < when:
            lo = pos
        else:
            hi = mid
    return lo


def records(mm, pattern, start, end=None):
    """Each record from start whose line has the pattern, with its offset."""
    pos, end = start, len(mm) if end is None else end
    while True:
        m = pattern.search(mm, pos, end)
        if not m:
            return
        d, offset = record_at(mm, m.start())
        if d:
            yield d, offset
        nl = mm.find(b"\n", m.start())
        if nl < 0:
            return
        pos = nl + 1


def human_message(d, path=None):
    """The Message in this record, or None if the user didn't send it."""
    if d.get("isSidechain") or d.get("isMeta") or d.get("isCompactSummary"):
        return None
    recorded = time_of(d)
    if d.get("type") == "user":
        origin, content = d.get("origin"), (d.get("message") or {}).get("content")
        if isinstance(d.get("sentAtMs"), (int, float)):
            sent = dt.datetime.fromtimestamp(d["sentAtMs"] / 1000, dt.timezone.utc)
        else:  # these are recorded as they're sent; anything else may have waited in the queue
            sent = recorded if d.get("promptSource") in ("typed", "suggestion_accepted") else None
    elif d.get("type") == "attachment":  # delivered while the supervisor was working
        a = d.get("attachment") or {}
        if a.get("type") != "queued_command":
            return None
        origin, content, sent = a.get("origin"), a.get("prompt"), time_of(a)
    else:
        return None
    if not isinstance(origin, dict) or origin.get("kind") != "human" or not recorded:
        return None
    return Message(sent, sent or recorded, SENT_AT.sub("", text_of(content)).strip(), path)


def assistant_text(d):
    if d.get("type") != "assistant" or d.get("isSidechain"):
        return None
    when = time_of(d)
    text = text_of((d.get("message") or {}).get("content"))
    return (when, text) if when and text.strip() else None


@contextlib.contextmanager
def transcripts():
    """The supervisor's transcripts, mapped: [(path, mmap)]."""
    with contextlib.ExitStack() as stack:
        out = []
        for path in sorted(glob.glob(os.path.join(glob.escape(PROJECT_DIR), "*.jsonl"))):
            if os.path.getsize(path) and session_title(path) == SESSION_NAME:
                f = stack.enter_context(open(path, "rb"))
                out.append((path, stack.enter_context(
                    mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ))))
        if not out:
            raise NotApproved(f"no transcript of a session named {SESSION_NAME} in {PROJECT_DIR}")
        yield out


def messages_since(maps, when):
    """Every message of the user's from `when` on, by time."""
    found = {}
    for path, mm in maps:
        for d, _ in records(mm, HUMAN, offset_before(mm, when)):
            m = human_message(d, path)
            if m and m.time >= when:
                found.setdefault((m.time, m.text), m)  # a resumed session may repeat records
    return sorted(found.values(), key=lambda m: m.time)


def waiting_since(maps, when):
    """[(time, text)] queued from `when` on that may not have been delivered yet. A dequeue
    record doesn't say what it took, so this is everything queued since the queue was last
    empty, less what's known to have been removed or delivered."""
    out = []
    for path, mm in maps:
        start = offset_before(mm, when)
        waiting, count = [], 0
        for d, _ in records(mm, QUEUE, start):
            op, text = d.get("operation"), text_of(d.get("content")).strip()
            if op == "enqueue":
                count += 1
                waiting.append((time_of(d), text))
            elif op in ("dequeue", "remove"):
                count = max(0, count - 1)
                if not count:
                    waiting = []
                elif text:
                    gone = next((w for w in waiting if w[1] == text), None)
                    if gone:
                        waiting.remove(gone)
        if waiting:
            delivered = {m.text for m in messages_since([(path, mm)], waiting[0][0] or when)}
            out += [w for w in waiting if w[0] and w[0] >= when and w[1] not in delivered]
    return sorted(out)


def last_time(mm):
    """The time of the newest record."""
    end = len(mm)
    while end > 0:
        d, start = record_at(mm, end - 1)
        if d and time_of(d):
            return time_of(d)
        end = start
    return None


def verify(maps, words, when, question):
    """Check the message and its question. Returns the assistant texts [(time, text)] from the
    one with the question up to the answer, and the user's other messages since the question."""
    at = [m for m in messages_since(maps, when) if m.sent == when]
    if not at:
        raise NotApproved(f"the user sent no message at {iso(when)} in the supervisor's transcript")
    answer = next((m for m in at if m.text == words.strip()), None)
    if not answer:
        raise NotApproved(f"the user's message at {iso(when)} has other words: {at[0].text!r}")
    mm = dict(maps)[answer.path]
    texts = []
    for d, _ in records(mm, ASSISTANT, offset_before(mm, when - QUESTION_WINDOW)):
        a = assistant_text(d)
        if a and a[0] > when + DISORDER:
            break
        # a record's time is when its text was complete, so an earlier answer hadn't seen it all
        if a and when - QUESTION_WINDOW <= a[0] <= when:
            texts.append(a)
    asked = [i for i, a in enumerate(texts) if squash(question) in squash(a[1])]
    if not asked:
        raise NotApproved(f"the question isn't in the supervisor's text in the {QUESTION_WINDOW.days}"
                          f" days before the message was sent: {question!r}")
    texts = texts[asked[-1]:]
    return texts, [m for m in messages_since(maps, texts[0][0]) if m != answer]


# --- the entries ---

@contextlib.contextmanager
def locked():
    os.makedirs(os.path.dirname(LEDGER), exist_ok=True)
    with open(os.path.join(os.path.dirname(LEDGER), ".approvals.json.lock"), "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def load():
    try:
        with open(LEDGER) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def save(entries):
    fd, tmp = tempfile.mkstemp(prefix=".approvals.", suffix=".tmp", dir=os.path.dirname(LEDGER))
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(entries, f, indent=2, ensure_ascii=False)
            f.write("\n")
        os.replace(tmp, LEDGER)
    except BaseException:
        os.unlink(tmp)
        raise


def target_of(args):
    """The one thing approved: a commit of a repo, or a path."""
    def absolute(p):
        p = os.path.expanduser(p)
        if not os.path.isabs(p):
            args.parser.error(f"{p} must be an absolute path")
        return os.path.normpath(p)
    if args.path and not (args.repo or args.sha):
        return {"path": absolute(args.path)}
    if args.repo and args.sha and not args.path:
        if not re.fullmatch(r"[0-9a-f]{40}", args.sha):
            args.parser.error("--sha must be the full 40-character commit")
        return {"repo": absolute(args.repo), "sha": args.sha}
    args.parser.error("give either --repo with --sha, or --path")


def show_target(t):
    return t["path"] if "path" in t else f"{t['repo']} at {t['sha']}"


def state(e):
    if e.get("used"):
        return f"used {e['used']}"
    return "expired" if parse_time(e["expires"]) <= now() else "open"


def quote(text):
    return "\n".join("  > " + line for line in text.splitlines())


def add(args):
    words = (sys.stdin.read() if args.words == "-" else args.words).strip()
    if not words:
        args.parser.error("--words is empty")
    if len(squash(args.question)) < MIN_QUESTION:
        args.parser.error(f"--question needs at least {MIN_QUESTION} characters, so it names one question")
    if not 0 < args.days <= MAX_DAYS:
        args.parser.error(f"--days must be 1 to {MAX_DAYS}")
    try:
        at = parse_time(args.at) if args.at else None
    except ValueError:
        args.parser.error(f"--at isn't an ISO time: {args.at}")
    target, life = target_of(args), dt.timedelta(days=args.days)
    with transcripts() as maps:
        recent = messages_since(maps, now() - life)
        same = [m for m in recent if m.text == words]
        if at:  # to the second or the minute, as the time is usually read off a screen
            same = [m for m in same if abs(m.time - at) <= dt.timedelta(minutes=1)]
        if not same:
            part = [m for m in recent if words in m.text and words != m.text]
            raise NotApproved(
                f"these words are only part of the user's message at {iso(part[-1].time)}; give all of it:\n"
                f"{quote(part[-1].text)}" if part else
                f"no message from the user with exactly these words in the last {args.days} days"
                + (f" within a minute of {args.at}" if at else ""))
        if len(same) > 1:
            raise NotApproved("the user sent these words more than once; pick one with --at: "
                              + ", ".join(iso(m.time) for m in same))
        when = same[0].sent
        if not when:
            raise NotApproved("the transcript doesn't say when the user sent this message (only when"
                              f" it was delivered, {iso(same[0].time)}), so it can't be tied to a question")
        verify(maps, words, when, args.question)
    entry = {"for": args.worker, "what": args.what, "target": target, "question": args.question,
             "words": words, "at": iso(when), "expires": iso(when + life), "used": None}
    with locked():
        entries = load()
        if args.id in entries:
            raise NotApproved(f"there's already an entry {args.id}; ids aren't reused")
        entries[args.id] = entry
        save(entries)
    print(f"added {args.id}: {args.what}\n  for {args.worker}: {show_target(target)}\n"
          f"  answered {entry['at']}, expires {entry['expires']}")


def checked_entry(entries, args):
    e = entries.get(args.id)
    if not e:
        raise NotApproved(f"no entry {args.id}")
    if state(e) != "open":
        raise NotApproved(f"{args.id} is {state(e)} (expiry {e['expires']})")
    if e["for"] != args.worker:
        raise NotApproved(f"{args.id} is for {e['for']}, not {args.worker}")
    target = target_of(args)
    if e["target"] != target:
        raise NotApproved(f"{args.id} is for {show_target(e['target'])}, not {show_target(target)}")
    when = parse_time(e["at"])
    if parse_time(e["expires"]) > when + dt.timedelta(days=MAX_DAYS):
        raise NotApproved(f"{args.id} expires {e['expires']}, over {MAX_DAYS} days after the answer:"
                          " it was edited by hand")
    with transcripts() as maps:
        texts, others = verify(maps, e["words"], when, e["question"])
        waiting = waiting_since(maps, texts[0][0])
        looked = "; ".join(f"{os.path.basename(p)} up to {iso(t) if t else '?'}"
                           for p, t in ((p, last_time(mm)) for p, mm in maps))
    print(f"{args.id}: {e['what']}\n  for {e['for']}: {show_target(e['target'])}\n"
          f"  expires {e['expires']}, single use\n"
          f"Recorded as the answer to:\n{quote(e['question'])}\n"
          f"The supervisor's whole text with it, {iso(texts[0][0])}:\n{quote(texts[0][1])}")
    between = sorted([(t, "supervisor", text) for t, text in texts[1:]]
                     + [(m.time, "USER", m.text) for m in others if m.time < when])
    if between:
        print(f"Then {len(between)} more before the answer. Check that the answer is to the question"
              " above, and that nothing here changes it:")
        for t, who, text in between:
            print(f"- {who}, {iso(t)}\n{quote(text)}")
    print(f"The user answered {e['at']}:\n{quote(e['words'])}")
    later = [m for m in others if m.time >= when]
    print(f"Later messages from the user found: {len(later)}. If one takes this back or changes it,"
          " stop and ask the supervisor.")
    for m in later:
        print(f"- {iso(m.time)}{'' if m.sent else ' (delivered; when it was sent is unknown)'}\n"
              f"{quote(m.text)}")
    if waiting:
        print(f"Possibly still queued for the supervisor, sender not verified: {len(waiting)}")
        for t, text in waiting:
            print(f"- {iso(t)}\n{quote(text or '(no text recorded)')}")
    print(f"Looked at {looked}. A message may still be on its way, so this can't show that the user"
          " hasn't changed their mind.")
    print("This doesn't cover a merge to a default branch, a deletion, spending or publishing, and"
          " it isn't a way past a permission check.")
    return e


def check(args):
    checked_entry(load(), args)
    print(f"PASSED: {args.id}, not used yet. Run `use` right before the step.")


def use(args):
    with locked():
        entries = load()
        e = checked_entry(entries, args)
        e["used"] = iso(now())
        save(entries)
    print(f"PASSED: {args.id} is now used. It covers this one step.")


def show_list(args):
    shown = [(i, e) for i, e in load().items() if args.all or state(e) == "open"]
    for i, e in shown:
        print(f"{i}: {state(e)}; for {e['for']}; {e['what']}; {show_target(e['target'])};"
              f" expires {e['expires']}\n{quote(e['words'])}")
    if not shown:
        print("no entries" if args.all else "no open entries")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    subs = parser.add_subparsers(dest="command", required=True)

    def command(name, run):
        p = subs.add_parser(name)
        p.set_defaults(run=run, parser=p)
        return p
    for name, run in (("add", add), ("check", check), ("use", use)):
        p = command(name, run)
        p.add_argument("id")
        p.add_argument("--for", dest="worker", required=True)
        p.add_argument("--repo")
        p.add_argument("--sha")
        p.add_argument("--path")
        if name == "add":
            p.add_argument("--what", required=True)
            p.add_argument("--question", required=True)
            p.add_argument("--words", required=True)
            p.add_argument("--at")
            p.add_argument("--days", type=int, default=DEFAULT_DAYS)
    command("list", show_list).add_argument("--all", action="store_true")
    args = parser.parse_args()
    try:
        args.run(args)
    except NotApproved as err:
        print(f"NOT APPROVED: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
