#!/usr/bin/env bash
# Tests for brief_check.py. Builds a fake $HOME with a repo and a worktree in a scratch dir.
# Usage: test_brief_check.sh
set -u

here="$(cd "$(dirname "$0")" && pwd)"
check="$here/brief_check.py"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home"
failures=0

fail() { echo "FAIL: $*"; failures=$((failures + 1)); }
pass() { echo "ok:   $*"; }
# expect <name> <exit code> <brief text>: writes a task file with that text, runs the check
expect() {
  local name="$1" want="$2"
  printf '%s\n' "$3" >"$scratch/task.md"
  python3 "$check" "$scratch/task.md" >"$scratch/out" 2>&1
  local got=$?
  if [ "$got" -eq "$want" ]; then pass "$name"; else fail "$name: exit $got, want $want ($(cat "$scratch/out"))"; fi
}
# says <name> <text>: the last run's output contains text
says() { if grep -qF -- "$2" "$scratch/out"; then pass "$1"; else fail "$1: output was $(cat "$scratch/out")"; fi; }

repo="$HOME/code/proj"
wt="$HOME/code/.supervisor/worktrees/proj/feature"
mkdir -p "$repo/docs" "$HOME/code/.supervisor/worktrees/proj/stale"
git -C "$repo" init -q -b main
echo doc >"$repo/docs/a.md"
git -C "$repo" add docs/a.md
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m init
git -C "$repo" worktree add -q -b feature "$wt" main

expect "every path exists" 0 "## Brief
- Repo: $repo. Branch: feature off origin/main. Worktree: ~/code/.supervisor/worktrees/proj/feature.
- Context: \`~/code/proj/docs/a.md\`:12, $repo/docs/a.md:3-9 and (~/code/proj/docs)."
says "counts each distinct path" "ok: 5 path(s) exist"
expect "a missing path fails" 1 "## Brief
- Context: ~/code/proj/docs/gone.md and ~/code/proj/docs/a.md."
says "names the missing path and its line" "line 2: ~/code/proj/docs/gone.md doesn't exist"
expect "a missing worktree fails" 1 "## Brief
- Worktree: ~/code/.supervisor/worktrees/proj/other"
says "names the missing worktree" "proj/other doesn't exist"
expect "a leftover worktree directory fails" 1 "## Brief
- Worktree: ~/code/.supervisor/worktrees/proj/stale"
says "says it isn't a worktree" "isn't in a git worktree"
expect "a file inside a worktree passes" 0 "## Brief
- Read $wt/docs/a.md"
expect "Repo: must be a repository's top" 1 "## Brief
- Repo: $repo/docs. Branch: x."
says "says Repo isn't a repository" "isn't the top of a git repository"
expect "the same path as plain text passes" 0 "## Brief
- See $repo/docs, then Repo: $repo."
expect "(new) paths, placeholders and variables are skipped" 0 "## Brief
- Worktree: ~/code/.supervisor/worktrees/proj/next (new). Plan: ~/code/<repo>/plan.md, \$HOME/x, ~/code/*/y, /tmp/{a,b}."
expect "(new) after a closing backtick or quote is skipped" 0 "## Brief
- Write \`~/code/.supervisor/nothere.md\` (new) and '~/code/also-new.md'(new)."
expect "(skip) marks a path that isn't on this machine" 0 "## Brief
- On the phone: \`/data/local/tmp/gth\` (skip), /proc/nothere (skip)."
expect "an unmarked missing device path still fails" 1 "## Brief
- On the phone: /data/local/tmp/gth"
expect "~15, ~200+, ~40% and ~word aren't paths" 0 "## Brief
- About ~15 files, ~200+ lines, ~40% faster, ~lines 292-297, ~nobody/code."
expect "single-component absolute paths are skipped unless they exist" 0 "## Brief
- Run /compact, then /plugin install, and see /b."
expect "an existing single-component path is still checked" 0 "## Brief
- Logs in /tmp."
expect "a missing multi-component absolute path fails" 1 "## Brief
- Copy /compact/nothere."
expect "punctuation after a :line suffix is dropped" 0 "## Brief
- See ~/code/proj/docs/a.md:12. Then ~/code/proj/docs/a.md:3-9: and (~/code/proj/docs/a.md:4)."
expect "a path in bold is checked" 1 "## Brief
- **~/code/proj/nothere** and *~/code/proj/alsonot*"
says "names the bold path" "~/code/proj/nothere doesn't exist"
expect "a bold path with a :line suffix passes" 0 "## Brief
- **~/code/proj/docs/a.md:12**."
expect "words with slashes and URLs aren't paths" 0 "## Brief
- and/or origin/main https://example.com/a/b feature/x"
expect "only the last ## Brief section counts" 0 "## Brief
- ~/code/proj/old-missing
## Checkpoints
- ~/code/proj/also-missing
## Brief (run)
- ~/code/proj/docs/a.md
## Report (implementer, abc1234)
- ~/code/proj/missing-in-report"
expect "a file without ## Brief is checked whole" 1 "- ~/code/proj/nope"
expect "a brief without paths passes" 0 "## Brief
- Fix the typo."
python3 "$check" >/dev/null 2>&1; [ $? -eq 2 ] && pass "no argument exits 2" || fail "no argument didn't exit 2"
python3 "$check" "$scratch/absent.md" >/dev/null 2>&1; [ $? -eq 2 ] && pass "an unreadable file exits 2" || fail "unreadable file didn't exit 2"
printf '## Brief\n\377\376\n' >"$scratch/binary.md"
python3 "$check" "$scratch/binary.md" >"$scratch/out" 2>&1; [ $? -eq 2 ] && ! grep -q Traceback "$scratch/out" \
  && pass "a non-UTF-8 file exits 2 without a traceback" || fail "non-UTF-8 file: $(cat "$scratch/out")"

echo
if [ "$failures" -eq 0 ]; then echo "all tests passed"; else echo "$failures failed"; exit 1; fi
