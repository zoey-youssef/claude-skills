#!/usr/bin/env python3
"""Repo lint for the claude-skills marketplace, run by scripts/check.sh.

Subcommands (each prints one line per problem and exits 1 if it found any):
  frontmatter  every SKILL.md and agent .md has YAML frontmatter that parses, with a `name` and
               a `description` (an unquoted value containing ": " doesn't parse, and
               `claude plugin validate` doesn't catch it)
  skills       every agent's `skills:` entry names a skill directory in the repo, or a skill
               listed in EXTERNAL_SKILLS
  paths        every path cited in skills, agents and README.md exists in the repo; a
               ~/.claude/skills/<x>/... path whose <x> is in EXTERNAL_SKILLS isn't checked
  versions B   every plugin whose files changed since B (compared with the working tree,
               untracked files included) has a higher `version` in its plugin.json than at B,
               and marketplace.json, if it lists versions, matches plugin.json

Run from anywhere; paths are resolved against the repo root (this script's parent's parent).
"""
import glob
import json
import os
import re
import subprocess
import sys

try:
    import yaml
except ImportError:
    sys.exit("lint.py needs PyYAML: pip install pyyaml")

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Cited paths that deliberately don't exist in the repo, as written in the docs. Keep each with
# the reason it's exempt.
PATH_EXCEPTIONS = {
    # none yet
}

# Skills that live in another repo and are linked into ~/.claude/skills there, so agents may
# preload them and docs may cite them. Listed by name only: CI checks out this repo alone, so
# their files can't be checked. Keep each with the repo it lives in.
EXTERNAL_SKILLS = {
    "kb-use": "~/code/research (skills/kb-use)",
    "kb-write": "~/code/research (skills/kb-write)",
}

problems = []


def problem(msg):
    problems.append(msg)
    print(f"FAIL: {msg}")


def rel(path):
    return os.path.relpath(path, ROOT)


def skill_files():
    return sorted(glob.glob(os.path.join(ROOT, "plugins/*/skills/*/SKILL.md")))


def agent_files():
    return sorted(glob.glob(os.path.join(ROOT, "plugins/*/agents/*.md")))


def skill_dirs():
    """Skill name -> list of skill directories (repo-relative) with that name."""
    dirs = {}
    for f in skill_files():
        d = os.path.dirname(f)
        dirs.setdefault(os.path.basename(d), []).append(rel(d))
    return dirs


def frontmatter(path, report=problem):
    """The parsed frontmatter of a Markdown file, or None after reporting why it has none."""
    with open(path, encoding="utf-8") as fh:
        lines = fh.read().split("\n")
    if not lines or lines[0].rstrip() != "---":
        report(f"{rel(path)}: no frontmatter (the first line isn't ---)")
        return None
    try:
        end = next(i for i in range(1, len(lines)) if lines[i].rstrip() == "---")
    except StopIteration:
        report(f"{rel(path)}: frontmatter has no closing ---")
        return None
    try:
        data = yaml.safe_load("\n".join(lines[1:end]))
    except yaml.YAMLError as e:
        where = getattr(e, "problem_mark", None)
        line = f" (line {where.line + 2})" if where else ""
        report(f"{rel(path)}: frontmatter isn't valid YAML{line}: {getattr(e, 'problem', e)}; "
                'quote a value that contains ": "')
        return None
    if not isinstance(data, dict):
        report(f"{rel(path)}: frontmatter isn't a mapping")
        return None
    return data


def check_frontmatter():
    for f in skill_files() + agent_files():
        data = frontmatter(f)
        if data is None:
            continue
        for key in ("name", "description"):
            if not isinstance(data.get(key), str) or not data[key].strip():
                problem(f"{rel(f)}: frontmatter has no `{key}` string")
        if f.endswith("SKILL.md") and data.get("name") not in (None, os.path.basename(os.path.dirname(f))):
            problem(f"{rel(f)}: name `{data['name']}` isn't its directory's name")


def check_skills():
    dirs = skill_dirs()
    for name in sorted(EXTERNAL_SKILLS.keys() & dirs.keys()):
        problem(f"skill `{name}` is in EXTERNAL_SKILLS but also has a directory {dirs[name][0]}: "
                "drop it from the list")
    for f in agent_files():
        data = frontmatter(f, report=lambda msg: None)  # check_frontmatter reports these
        if not data or "skills" not in data:
            continue
        skills = data["skills"]
        if isinstance(skills, str):
            skills = [s.strip() for s in skills.split(",")]
        if not isinstance(skills, list):
            problem(f"{rel(f)}: `skills:` isn't a list")
            continue
        for s in skills:
            if s not in dirs and s not in EXTERNAL_SKILLS:
                problem(f"{rel(f)}: skill `{s}` has no directory plugins/*/skills/{s} "
                        "and isn't in EXTERNAL_SKILLS")


# A path character, and the prefixes a cited path starts with. `<x>` is a placeholder and `*` a
# glob; either matches any one path component (at least one file must match).
PCH = r"[A-Za-z0-9_.*<>/-]"
HOME_SKILL = re.compile(rf"~/\.claude/skills/({PCH}+)")
HOME_AGENT = re.compile(rf"~/\.claude/agents/({PCH}+)")
REPO_REL = re.compile(rf"(?<![A-Za-z0-9_.~/-])((?:plugins|scripts|\.claude-plugin|\.github)/{PCH}*)")


def to_glob(path):
    return re.sub(r"<[^>/]*>", "*", path)


def cited_paths(text, skill_names):
    """(line number, as written, repo-relative glob) for each path cited in text."""
    skill_rel = re.compile(rf"(?<![A-Za-z0-9_.~/-])((?:{'|'.join(map(re.escape, skill_names))})/{PCH}+)")
    for n, line in enumerate(text.split("\n"), 1):
        for m in HOME_SKILL.finditer(line):
            if m.group(1).split("/")[0] in EXTERNAL_SKILLS:
                continue  # lives in another repo; see EXTERNAL_SKILLS
            yield n, m.group(0), "plugins/*/skills/" + m.group(1)
        for m in HOME_AGENT.finditer(line):
            yield n, m.group(0), "plugins/*/agents/" + m.group(1)
        for m in REPO_REL.finditer(line):
            yield n, m.group(1), m.group(1)
        for m in skill_rel.finditer(line):
            yield n, m.group(1), "plugins/*/skills/" + m.group(1)


def check_paths():
    skill_names = sorted(skill_dirs(), key=len, reverse=True)
    docs = skill_files() + sorted(glob.glob(os.path.join(ROOT, "plugins/*/skills/*/**/*.md"), recursive=True))
    docs = sorted(set(docs + agent_files() + [os.path.join(ROOT, "README.md")]))
    for f in docs:
        with open(f, encoding="utf-8") as fh:
            text = fh.read()
        for n, written, pattern in cited_paths(text, skill_names):
            written = written.rstrip(".")
            pattern = to_glob(pattern.rstrip(".").rstrip("/"))
            if written in PATH_EXCEPTIONS:
                continue
            if not glob.glob(os.path.join(ROOT, pattern)):
                problem(f"{rel(f)}:{n}: cites {written}, but nothing matches {pattern}")


def git(*args):
    return subprocess.run(["git", "-C", ROOT, *args], check=True, capture_output=True, text=True).stdout


def parse_version(v):
    m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:[-+].*)?", v or "")
    return tuple(map(int, m.groups())) if m else None


def check_versions(base):
    try:
        point = git("merge-base", base, "HEAD").strip()
    except subprocess.CalledProcessError as e:
        problem(f"can't compare with base {base}: {e.stderr.strip()}")
        return
    # --no-renames: a file moved between plugins changes both. Untracked files count too, so a new
    # file needs a bump before it's committed.
    changed = git("diff", "--name-only", "--no-renames", point, "--").split("\n")
    changed += git("ls-files", "--others", "--exclude-standard", "plugins/").split("\n")
    changed = [p for p in changed if p]
    plugins = sorted({p.split("/")[1] for p in changed if p.startswith("plugins/") and p.count("/") >= 2})
    with open(os.path.join(ROOT, ".claude-plugin/marketplace.json"), encoding="utf-8") as fh:
        listed = {p["name"]: p.get("version") for p in json.load(fh)["plugins"]}
    for name in plugins:
        manifest = f"plugins/{name}/.claude-plugin/plugin.json"
        if not os.path.exists(os.path.join(ROOT, manifest)):
            continue  # removed plugin; claude plugin validate checks the marketplace
        with open(os.path.join(ROOT, manifest), encoding="utf-8") as fh:
            now = json.load(fh).get("version")
        try:
            before = json.loads(git("show", f"{point}:{manifest}")).get("version")
        except subprocess.CalledProcessError:
            print(f"ok:   {name} is new since {base}")
            continue
        if parse_version(now) is None:
            problem(f"{manifest}: version {now!r} isn't MAJOR.MINOR.PATCH")
        elif parse_version(before) is not None and parse_version(now) <= parse_version(before):
            problem(f"{name}: files changed since {base} but {manifest} version is {now}, "
                    f"not above {before}: bump it once for this change")
        else:
            print(f"ok:   {name} {before} -> {now}")
        if listed.get(name) is not None and listed[name] != now:
            problem(f".claude-plugin/marketplace.json lists {name} {listed[name]}, plugin.json has {now}")


def main(argv):
    cmds = {"frontmatter": check_frontmatter, "skills": check_skills, "paths": check_paths}
    if len(argv) == 2 and argv[0] == "versions":
        check_versions(argv[1])
    elif len(argv) == 1 and argv[0] in cmds:
        cmds[argv[0]]()
    else:
        sys.exit(__doc__)
    if not problems:
        print("ok:   no problems")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
