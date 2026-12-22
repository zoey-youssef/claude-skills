#!/usr/bin/env python3
"""The board: what the supervisor's work looks like to the user, made from the one place it's
written, the ledger. Every view (the status page, a terminal, a mod) shows this output and
keeps no text of its own.

  board.py [--ledger FILE] [--sessions FILE] [--usage FILE] [--out FILE] [--machine NAME=TEXT ...]

Prints JSON (or writes it to --out, atomically):
  updatedAt, needs: [text], machines: [{name, text}], usage: {session, week},
  tasks: [{id, title, now, group, state}]

From the ledger's table: `title` and `plain` (what's happening, in the user's words), and
`stage`. A row without a title isn't shown: that's how parked rows stay off the board. The
bullets under `## Needs Zoey` are `needs`; "- none" is an empty list.

`state` is worked out, never written: `working` (a session of the task is busy), `waiting` (its
session is idle, or it has none: a run, CI or another task), `queued` (stage planned or
approved), `you` (stage awaiting-approval or awaiting-merge), `stuck` (stage blocked or stalled).
`--sessions` reads a saved `claude agents --json` instead of running it.
"""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time

HOME = os.path.expanduser("~/code/.supervisor")
CELL = re.compile(r"(?<!\\)\|")
EMPTY = ("", "—", "-")


def table(text):
    rows, header = [], None
    for line in text.splitlines():
        if not line.startswith("|"):
            if header:
                break
            continue
        cells = [c.strip() for c in CELL.split(line.strip())[1:-1]]
        if header is None:
            if cells and cells[0].lower() == "id":
                header = [c.lower() for c in cells]
        elif not set("".join(cells)) <= set("-: "):
            if len(cells) != len(header):
                raise ValueError("row %s has %d cells, the header %d" % (cells[0], len(cells), len(header)))
            rows.append(dict(zip(header, cells)))
    if header is None:
        raise ValueError("no table with an id column")
    return rows


def needs(text):
    found = re.search(r"^## Needs Zoey\n(.*?)(?=^## |\Z)", text, re.S | re.M)
    said = re.findall(r"^- (.+)$", found.group(1), re.M) if found else []
    return [s for s in said if s.strip().lower().rstrip(".") != "none"]


def state(row, sessions):
    stage = row.get("stage", "")
    if stage.startswith(("blocked", "stalled")):
        return "stuck"
    if stage in ("awaiting-approval", "awaiting-merge"):
        return "you"
    mine = [s for s in sessions if s.get("name") == row["id"] or str(s.get("name", "")).startswith(row["id"] + "-")]
    # Another task's id may begin with this one's: `rows` settles that in tasks().
    if any(s.get("status") == "busy" for s in mine):
        return "working"
    return "queued" if stage in ("planned", "approved") else "waiting"


def tasks(rows, sessions):
    ids = sorted((r["id"] for r in rows), key=len, reverse=True)

    def owner(name):
        return next((i for i in ids if name == i or name.startswith(i + "-")), None)

    out = []
    for row in rows:
        if row.get("title", "") in EMPTY:
            continue
        mine = [s for s in sessions if owner(str(s.get("name", ""))) == row["id"]]
        now = row.get("plain", "")
        out.append({"id": row["id"], "title": row["title"], "now": "" if now in EMPTY else now, "group": row.get("group", "") if row.get("group", "") not in EMPTY else "Everything else", "state": state(row, mine)})
    return out


def live(path):
    if path:
        with open(path) as f:
            data = json.load(f)
    else:
        data = json.loads(subprocess.run(["claude", "agents", "--json"], capture_output=True, text=True, check=True, timeout=30).stdout)
    return data if isinstance(data, list) else data.get("agents", [])


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--ledger", default=os.path.join(HOME, "ledger.md"))
    p.add_argument("--usage", default=os.path.join(HOME, "usage.json"))
    p.add_argument("--sessions")
    p.add_argument("--out")
    p.add_argument("--machine", action="append", default=[], metavar="NAME=TEXT")
    a = p.parse_args(argv)
    with open(a.ledger) as f:
        text = f.read()
    try:
        with open(a.usage) as f:
            usage = json.load(f)
        used = {k: {"percent": usage[k]["percentUsed"], "resetsAt": usage[k]["resetsAt"]} for k in ("session", "week")}
    except (OSError, KeyError, ValueError):
        used = None
    board = {
        "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "needs": needs(text),
        "machines": [dict(zip(("name", "text"), m.split("=", 1))) for m in a.machine],
        "usage": used,
        "tasks": tasks(table(text), live(a.sessions)),
    }
    said = json.dumps(board, ensure_ascii=False, indent=1)
    if not a.out:
        print(said)
        return
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(a.out)))
    with os.fdopen(fd, "w") as f:
        f.write(said + "\n")
    os.replace(tmp, a.out)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as e:
        sys.exit("board: %s" % e)
