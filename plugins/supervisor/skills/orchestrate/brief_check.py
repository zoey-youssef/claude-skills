#!/usr/bin/env python3
"""Check that every path and worktree a brief names exists, before its worker is spawned.

Usage:
  brief_check.py <task file>

Reads the task file's last `## Brief…` section (up to the next `## ` heading), or the whole
file when it has none. Then, for each absolute or `~/` path in it (`~15` or `~word` isn't one):
  - the path must exist;
  - a path under `.supervisor/worktrees/` must be inside a git work tree (a leftover
    directory of a removed worktree isn't);
  - the path on a `Repo:` field must be the top of a git repository.
Skipped: paths with a placeholder or variable (`<`, `*`, `$`, `{`); paths followed by `(new)`,
which the worker creates (e.g. an implementer's worktree), or by `(skip)`, which aren't on
this machine (a device's or another host's path), either one after an optional closing
backtick or quote; and single-component absolute paths (`/compact`, `/b`) unless they exist,
since those are usually commands or fragments. Trailing punctuation, a closing `**` (a path
in bold) and then a trailing `:<line>` or `:<line>-<line>` are dropped. `~` expands to $HOME.

Prints one line per problem and exits 1 if there were any, 0 when every path checks out
(printing how many it checked), 2 on a usage error or an unreadable file.
"""

import os
import re
import subprocess
import sys

# A path starts at the beginning of a line or after a space, quote, backtick, bracket or `*`, so
# `and/or`, `origin/main` and URLs aren't taken for paths. The home form is `~/...` or a bare
# `~`, so `~15` and `~lines` aren't paths. A `(new)` or `(skip)` marker may follow after a
# closing backtick or quote.
PCHARS = r"[^\s`'\"()\[\],;]"
PATH = re.compile(rf"(?:^|(?<=[\s`'\"(\[*]))(~/{PCHARS}*|~(?!{PCHARS})|/{PCHARS}*)"
                  r"(?:[`'\"]?\s*\((new|skip)\))?")
PLACEHOLDER = re.compile(r"[<>*${}]")
REPO_FIELD = re.compile(r"\bRepo:\s*`?((?:~|/)[^\s`'\"(),;]*)")


def brief_section(text):
    lines = text.split("\n")
    starts = [i for i, line in enumerate(lines) if re.match(r"## Brief\b", line)]
    if not starts:
        return list(enumerate(lines, 1))
    out = []
    for i in range(starts[-1], len(lines)):
        if i > starts[-1] and lines[i].startswith("## "):
            break
        out.append((i + 1, lines[i]))
    return out


def clean(path):
    # Punctuation and bold markers first, so `a.md:12.` and `**a.md:12**` keep their `:12`.
    out = re.sub(r"\*\*$", "", path.rstrip(".:!?")).rstrip(".:!?")
    out = re.sub(r":\d+(-\d+)?$", "", out)
    return out or path


def expand(path):
    if path == "~" or path.startswith("~/"):
        return os.environ.get("HOME", os.path.expanduser("~")) + path[1:]
    return path


def git_top(path):
    r = subprocess.run(["git", "-C", path, "rev-parse", "--show-toplevel"],
                       capture_output=True, text=True)
    return os.path.realpath(r.stdout.strip()) if r.returncode == 0 else None


def check(lines):
    problems, checked, seen = [], 0, set()
    for n, line in lines:
        repos = {clean(m.group(1)) for m in REPO_FIELD.finditer(line)}
        for m in PATH.finditer(line):
            written, marker = clean(m.group(1)), m.group(2)
            if marker or PLACEHOLDER.search(written) or written in ("/", "~"):
                continue
            if re.fullmatch(r"/[^/]+", written) and not os.path.exists(written):
                continue
            key = (written, written in repos)
            if key in seen:
                continue
            seen.add(key)
            checked += 1
            path = expand(written)
            if not os.path.exists(path):
                problems.append(f"line {n}: {written} doesn't exist")
                continue
            top = git_top(path if os.path.isdir(path) else os.path.dirname(path))
            if "/.supervisor/worktrees/" in path and top is None:
                problems.append(f"line {n}: {written} exists but isn't in a git worktree")
            if written in repos and top != os.path.realpath(path):
                problems.append(f"line {n}: Repo {written} isn't the top of a git repository")
    return problems, checked


def main(argv):
    if len(argv) != 1 or argv[0] in ("-h", "--help"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    try:
        with open(argv[0], encoding="utf-8") as fh:
            text = fh.read()
    except (OSError, UnicodeDecodeError) as e:
        print(f"can't read {argv[0]}: {e}", file=sys.stderr)
        return 2
    problems, checked = check(brief_section(text))
    for p in problems:
        print(p)
    if problems:
        return 1
    print(f"ok: {checked} path(s) exist")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
