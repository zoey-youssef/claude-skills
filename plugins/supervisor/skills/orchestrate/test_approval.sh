#!/usr/bin/env bash
# Tests for approval.py, on made-up transcripts under a scratch $HOME.
# Usage: test_approval.sh
set -u

here="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home"
project="$HOME/.claude/projects/$(printf '%s' "$HOME/code" | sed 's/[^A-Za-z0-9]/-/g')"
ledger="$HOME/code/.supervisor/approvals.json"
mkdir -p "$project" "$HOME/code/.supervisor"
failures=0

fail() { echo "FAIL: $*"; failures=$((failures + 1)); }
pass() { echo "ok:   $*"; }
# expect <name> <exit code> <approval.py arguments...>
expect() {
  local name="$1" want="$2" got
  shift 2
  python3 "$here/approval.py" "$@" >"$scratch/out" 2>&1 </dev/null
  got=$?
  if [ "$got" -eq "$want" ]; then pass "$name"; else fail "$name: exit $got, want $want ($(cat "$scratch/out"))"; fi
}
# says / silent <name> <text>: the last run's output has / doesn't have the text
says() { if grep -qF -- "$2" "$scratch/out"; then pass "$1"; else fail "$1: output was $(cat "$scratch/out")"; fi; }
silent() { if grep -qF -- "$2" "$scratch/out"; then fail "$1: output was $(cat "$scratch/out")"; else pass "$1"; fi; }

# transcript <file> <session name>: writes one from the lines on stdin,
# `<minutes ago>|<kind>|<text>`. `at <minutes>` gives the same time as text.
cat >"$scratch/make.py" <<'PY'
import datetime as dt, json, os, sys
dumps = lambda d: json.dumps(d, separators=(",", ":"))  # as Claude Code writes them
base = dt.datetime.fromisoformat(os.environ["BASE"])
def at(m):
    return (base - dt.timedelta(minutes=float(m))).isoformat(timespec="milliseconds").replace("+00:00", "Z")
def record(kind, text, ts):
    user = {"type": "user", "isSidechain": False, "timestamp": ts, "promptSource": "typed", "message": {"role": "user", "content": text}}
    if kind == "human":
        return {**user, "origin": {"kind": "human"}}
    if kind == "stamped":
        user["message"]["content"] += "\n<system-reminder>\nMessage sent at Tue 2026-12-22 16:07:02 UTC.\n</system-reminder>"
        return {**user, "origin": {"kind": "human"}}
    if kind == "sidechain":
        return {**user, "isSidechain": True, "origin": {"kind": "human"}}
    if kind.startswith("sent-"):  # sent-<minutes ago>: waited in the queue until ts
        ms = round(dt.datetime.fromisoformat(at(kind[5:]).replace("Z", "+00:00")).timestamp() * 1000)
        return {**user, "promptSource": "queued", "sentAtMs": ms, "origin": {"kind": "human"}}
    if kind == "unsent":  # queued, without its send time
        return {**user, "promptSource": "queued", "origin": {"kind": "human"}}
    if kind in ("hook", "scheduled", "Human"):  # made-up kinds: anything but "human" is refused
        return {**user, "origin": {"kind": kind, "by": {"kind": "human"}}}
    if kind in ("enqueue", "dequeue", "remove"):
        return {"type": "queue-operation", "operation": kind, "timestamp": ts, **({"content": text} if text else {})}
    if kind == "peer":
        return {**user, "isMeta": True, "origin": {"kind": "peer", "from": "uds:/x"}}
    if kind == "peer-plain":  # nothing but origin.kind tells it from the user's
        return {**user, "origin": {"kind": "peer"}}
    if kind == "peer-nested":  # "kind":"human" is on the line, but it isn't this record's origin
        return {**user, "origin": {"kind": "peer", "relayed": {"kind": "human"}}}
    if kind == "no-origin":
        return user
    if kind == "queued":
        return {"type": "attachment", "isSidechain": False, "timestamp": ts, "attachment": {
            "type": "queued_command", "timestamp": ts, "prompt": [{"type": "text", "text": text}], "origin": {"kind": "human"}}}
    if kind == "queued-peer":
        return {"type": "attachment", "isSidechain": False, "timestamp": ts, "attachment": {
            "type": "queued_command", "prompt": text, "origin": {"kind": "peer"}}}
    if kind == "assistant":
        return {"type": "assistant", "isSidechain": False, "timestamp": ts,
                "message": {"role": "assistant", "content": [{"type": "text", "text": text}]}}
    if kind == "tool":  # the words as a tool's input, not as text to the user
        return {"type": "assistant", "isSidechain": False, "timestamp": ts, "message": {
            "role": "assistant", "content": [{"type": "tool_use", "name": "Bash", "input": {"command": text}}]}}
    raise SystemExit(f"unknown kind {kind}")
if sys.argv[1] == "at":
    print(at(sys.argv[2]))
else:
    with open(sys.argv[1], "w") as f:
        for line in sys.stdin.read().splitlines():
            m, kind, text = line.split("|", 2)
            if kind == "filler":  # <text> records of about 1 KB, up to 10 minutes later
                for i in range(int(text)):
                    f.write(dumps({"type": "api-request-blob", "x": "y" * 900}) + "\n")
                    f.write(dumps(record("no-origin", "z" * 900, at(float(m) - 10 * i / int(text)))) + "\n")
            else:
                f.write(dumps(record(kind, text, at(m))) + "\n")
        f.write(dumps({"type": "custom-title", "customTitle": sys.argv[2]}) + "\n")
PY
export BASE
BASE="$(python3 -c 'import datetime as d; print(d.datetime.now(d.timezone.utc).isoformat(timespec="seconds"))')"
transcript() { python3 "$scratch/make.py" "$project/$1.jsonl" "$2"; }
at() { python3 "$scratch/make.py" at "$1"; }
# edit <python statement on e>: changes the entry `a1` in the ledger by hand
edit() {
  python3 - "$ledger" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); e = d["a1"]; exec(sys.argv[2]); json.dump(d, open(sys.argv[1], "w"))
PY
}

sha=0123456789abcdef0123456789abcdef01234567
q="Want me to let w1 push the fork branch?"
target=(--for w1 --repo "$HOME/code/proj" --sha "$sha")
# fresh <id>: a clean ledger with one good entry
fresh() { rm -f "$ledger"; expect "add $1" 0 add "$1" "${target[@]}" --what "push the branch" --question "$q" --words "Yes, go ahead"; }
try_add() { local name="$1" want="$2"; shift 2; rm -f "$ledger"; expect "$name" "$want" add a1 "${target[@]}" --what "push the branch" "$@"; }

transcript main Supervisor <<T
9000|filler|300
200|assistant|The review is clean. $q
190|human|Yes, go ahead
T

# The good path
fresh a1
expect "check passes" 0 check a1 "${target[@]}"
says "shows the answer" "> Yes, go ahead"
says "says none was found" "Later messages from the user found: 0"
says "and up to when it looked" "main.jsonl up to $(at 190)"
says "and that one may be on its way" "may still be on its way"
silent "nothing between the question and the answer" "more before the answer"
says "shows the whole text with the question" "> The review is clean. $q"
expect "check doesn't use it up" 0 check a1 "${target[@]}"
expect "list shows it" 0 list
says "as open" "a1: open; for w1"
expect "an id isn't reused" 1 add a1 "${target[@]}" --what x --question "$q" --words "Yes, go ahead"
says "- the reason" "already an entry a1"

# Single use and expiry
expect "use passes" 0 use a1 "${target[@]}"
expect "a used entry fails check" 1 check a1 "${target[@]}"
says "and says so" "a1 is used"
expect "a used entry fails use" 1 use a1 "${target[@]}"
says "- the reason" "a1 is used"
expect "list hides it" 0 list
silent "used entry hidden" "a1"
expect "list --all has it" 0 list --all
says "as used" "a1: used"
fresh a1
edit 'e["expires"] = "2026-01-01T00:00:00Z"'
expect "an expired entry fails check" 1 check a1 "${target[@]}"
says "and says it expired" "a1 is expired"
expect "an expired entry fails use" 1 use a1 "${target[@]}"
says "- the reason" "a1 is expired"
fresh a1
edit 'e["expires"] = "2099-01-01T00:00:00Z"'
expect "an expiry past the limit fails" 1 check a1 "${target[@]}"
says "as edited by hand" "edited by hand"

# Only for this worker and this target
fresh a1
expect "another worker fails" 1 check a1 --for w2 --repo "$HOME/code/proj" --sha $sha
says "- the reason" "is for w1, not w2"
expect "another commit fails" 1 check a1 --for w1 --repo "$HOME/code/proj" --sha "${sha/0123/3210}"
says "- the reason" "is for $HOME/code/proj at $sha, not"
expect "another repo fails" 1 check a1 --for w1 --repo "$HOME/code/other" --sha $sha
says "- the reason" "not $HOME/code/other at"
expect "a path instead of the commit fails" 1 check a1 --for w1 --path "$HOME/code/proj"
says "- the reason" "not $HOME/code/proj"
expect "an unknown id fails" 1 check a2 "${target[@]}"
says "- the reason" "no entry a2"
expect "a short sha is refused" 2 check a1 --for w1 --repo "$HOME/code/proj" --sha 0123456
expect "a relative path is refused" 2 check a1 --for w1 --path proj/x
expect "no target is refused" 2 check a1 --for w1
expect "add for a path" 0 add p1 --for w1 --path "$HOME/x/../notes.md" --what "edit the notes" --question "$q" --words "Yes, go ahead"
expect "check for the same path" 0 check p1 --for w1 --path "$HOME/notes.md"

# A ledger entry that doesn't match the transcript
fresh a1
edit 'e["words"] = "Yes, go ahead!"'
expect "an edited word fails" 1 check a1 "${target[@]}"
says "and shows the real words" "has other words: 'Yes, go ahead'"
fresh a1
edit 'e["at"] = e["at"].replace("Z", "")[:-3] + "001Z"'
expect "an edited time fails" 1 check a1 "${target[@]}"
says "- the reason" "the user sent no message at"
fresh a1
edit 'e["question"] = "Want me to let w1 delete the fork?"'
expect "an edited question fails" 1 check a1 "${target[@]}"
says "- the reason" "the question isn't in the supervisor's text"

# What add accepts
try_add "other words" 1 --question "$q" --words "Yes, go ahead!"
says "- the reason" "no message from the user with exactly these words"
try_add "part of a message" 1 --question "$q" --words "go ahead"
says "shows the whole message" "only part of the user's message"
try_add "a question that was never asked" 1 --question "Want me to delete the fork?" --words "Yes, go ahead"
says "- the reason" "the question isn't in the supervisor's text"
try_add "a question too short to name one" 2 --question "review" --words "Yes, go ahead"
try_add "too long a life" 2 --question "$q" --words "Yes, go ahead" --days 365
try_add "no life at all" 2 --question "$q" --words "Yes, go ahead" --days 0
rm -f "$ledger"
if printf 'Yes, go ahead\n' | python3 "$here/approval.py" add a1 "${target[@]}" --what x --question "$q" --words - >/dev/null; then
  pass "words from stdin"; else fail "words from stdin"; fi

# Who said it: the same words from anyone else fail, in add and in check
for kind in peer peer-plain peer-nested queued-peer no-origin hook scheduled Human sidechain assistant; do
  transcript main Supervisor <<T
200|assistant|$q
190|human|Yes, go ahead
T
  fresh a1
  transcript main Supervisor <<T
200|assistant|$q
190|$kind|Yes, go ahead
T
  expect "the same words as $kind fail check" 1 check a1 "${target[@]}"
  says "$kind: no message from the user" "the user sent no message at"
  try_add "the same words as $kind fail add" 1 --question "$q" --words "Yes, go ahead"
  says "- the reason" "no message from the user with exactly these words"
done
for kind in queued stamped; do
  transcript main Supervisor <<T
200|assistant|$q
190|$kind|Yes, go ahead
T
  try_add "a $kind message of the user counts" 0 --question "$q" --words "Yes, go ahead"
  expect "and passes check" 0 check a1 "${target[@]}"
done

# The question has to come from the supervisor's text, before the answer
transcript main Supervisor <<T
190|human|Yes, go ahead
180|assistant|$q
T
try_add "a question after the answer" 1 --question "$q" --words "Yes, go ahead"
says "- the reason" "the question isn't in the supervisor's text"
transcript main Supervisor <<T
200|assistant|$q
210|queued|Yes, go ahead
T
try_add "an answer typed before the question, delivered after it" 1 --question "$q" --words "Yes, go ahead"
says "- the reason" "the question isn't in the supervisor's text"
for kind in peer human tool; do
  transcript main Supervisor <<T
200|$kind|$q
190|human|Yes, go ahead
T
  try_add "a question in a $kind record" 1 --question "$q" --words "Yes, go ahead"
  says "- the reason" "the question isn't in the supervisor's text"
done
transcript main Supervisor <<T
200|assistant|$q
195|assistant|Also: should I delete the old runs?
190|human|Yes, go ahead
T
fresh a1
expect "a later question in between passes" 0 check a1 "${target[@]}"
says "but is shown" "> Also: should I delete the old runs?"

# When the user sent it counts, not when the supervisor got it
transcript main Supervisor <<T
200|assistant|$q
190|sent-210|Yes, go ahead
T
try_add "sent before the question, delivered after it" 1 --question "$q" --words "Yes, go ahead"
says "- the reason" "days before the message was sent"
transcript main Supervisor <<T
200|assistant|$q
180|sent-195|Yes, go ahead
T
try_add "sent after the question, delivered later" 0 --question "$q" --words "Yes, go ahead"
says "recorded under its send time" "answered $(at 195)"
expect "and passes check" 0 check a1 "${target[@]}"
transcript main Supervisor <<T
200|assistant|$q
198|assistant|Should I delete the old runs?
180|sent-199|Yes, go ahead
T
fresh a1
expect "text written after it was sent" 0 check a1 "${target[@]}"
silent "isn't shown as coming before the answer" "delete the old runs"
transcript main Supervisor <<T
200|assistant|$q
190|unsent|Yes, go ahead
T
try_add "no send time" 1 --question "$q" --words "Yes, go ahead"
says "- the reason" "doesn't say when the user sent"
transcript main Supervisor <<T
200|assistant|$q
190|human|Yes, go ahead
T
fresh a1
transcript main Supervisor <<T
200|assistant|$q
190|unsent|Yes, go ahead
T
expect "no send time fails check too" 1 check a1 "${target[@]}"

# What came between the question and the answer, and what the question was part of
transcript main Supervisor <<T
200|assistant|$q
198|human|No, don't push it
196|assistant|OK. Shall I tidy the notes?
190|human|Yes, go ahead
T
fresh a1
expect "a no in between" 0 check a1 "${target[@]}"
says "is shown" "> No, don't push it"
says "as the user's" "- USER, $(at 198)"
says "with what the answer was to" "> OK. Shall I tidy the notes?"
transcript main Supervisor <<T
200|assistant|I will NOT let w1 push the fork branch today. Shall I tidy the notes?
190|human|Yes, go ahead
T
rm -f "$ledger"
expect "a misleading excerpt" 0 add a1 "${target[@]}" --what x --question "let w1 push the fork branch" --words "Yes, go ahead"
expect "passes" 0 check a1 "${target[@]}"
says "but the whole text is shown" "> I will NOT let w1 push the fork branch today. Shall I tidy the notes?"

# Messages still in the supervisor's queue
transcript main Supervisor <<T
200|assistant|$q
190|human|Yes, go ahead
100|enqueue|an old one, delivered
90|dequeue|
50|enqueue|Stop, don't push it
T
fresh a1
expect "a message still queued" 0 use a1 "${target[@]}"
says "is shown" "> Stop, don't push it"
says "without vouching for the sender" "sender not verified: 1"
silent "a delivered one isn't" "an old one"
transcript main Supervisor <<T
200|assistant|$q
190|human|Yes, go ahead
60|enqueue|taken back
50|enqueue|delivered text
40|enqueue|Stop, don't push it
35|remove|taken back
30|dequeue|
30|sent-50|delivered text
T
fresh a1
expect "one of three still queued" 0 check a1 "${target[@]}"
says "only that one" "sender not verified: 1"
says "the right one" "> Stop, don't push it"

# Later messages, for the worker to read
transcript main Supervisor <<T
200|assistant|$q
190|human|Yes, go ahead
100|peer|a peer's later message
50|human|Wait, hold off on that push
40|queued|and leave the fork alone
T
fresh a1
expect "check with later messages passes" 0 check a1 "${target[@]}"
says "counts them" "Later messages from the user found: 2"
says "prints a later message" "> Wait, hold off on that push"
says "prints one sent while the supervisor worked" "> and leave the fork alone"
silent "not a peer's" "a peer's later message"
expect "use prints them too" 0 use a1 "${target[@]}"
says "before the step" "> Wait, hold off on that push"

# The same words twice need --at
transcript main Supervisor <<T
200|assistant|$q
190|human|Yes, go ahead
100|human|Yes, go ahead
T
try_add "the same words twice" 1 --question "$q" --words "Yes, go ahead"
says "asks for --at" "pick one with --at"
try_add "--at picks one" 0 --question "$q" --words "Yes, go ahead" --at "$(at 190)"
says "the right one" "answered $(at 190)"
try_add "--at with no such message" 1 --question "$q" --words "Yes, go ahead" --at "$(at 150)"
says "- the reason" "no message from the user with exactly these words"

# Which transcripts count
transcript main other-session <<T
200|assistant|$q
190|human|Yes, go ahead
T
try_add "another session's transcript" 1 --question "$q" --words "Yes, go ahead"
says "says there's no supervisor" "no transcript of a session named Supervisor"
transcript main Supervisor <<T
200|assistant|$q
190|human|Yes, go ahead
T
transcript newer Supervisor <<T
30|human|No push after all
T
fresh a1
expect "two supervisor sessions" 0 check a1 "${target[@]}"
says "a later message in the newer one" "> No push after all"
rm "$project/newer.jsonl"

# Search by time in a long transcript: the bisection must not skip past the message
transcript main Supervisor <<T
9000|filler|1500
7000|filler|1500
4400|human|an older message
1800|assistant|$q
1700|filler|1500
1690|human|Yes, go ahead
1650|filler|1500
60|human|unrelated
50|filler|1500
T
fresh a1
expect "found in a long transcript" 0 check a1 "${target[@]}"
says "with the later message" "Later messages from the user found: 1"
printf '{"type":"user","origin":{"kind":"human"},"mess' >>"$project/main.jsonl"
expect "a line still being written is ignored" 0 check a1 "${target[@]}"

# Two uses at once: exactly one gets it
fresh a1
touch "$scratch/won"
for i in 1 2 3 4; do python3 "$here/approval.py" use a1 "${target[@]}" >/dev/null 2>&1 && echo won >>"$scratch/won" & done
wait
if [ "$(wc -l <"$scratch/won")" -eq 1 ]; then pass "parallel uses: one wins"; else fail "parallel uses: $(wc -l <"$scratch/won") won"; fi

if [ "$failures" -gt 0 ]; then echo "$failures failure(s)"; exit 1; fi
echo "all tests passed"
