#!/bin/bash
# Merge a reviewed, green working branch into the default branch and close the task out.
# Only run it once the merge is allowed (the user's OK or a standing grant): it pushes.
#
# Usage: merge_and_close.sh --repo <path> --branch <branch> --id <ledger id>
#                           [--worker <session name>]... [--no-ci-check] [--allow-gitlinks]
#
# Steps, stopping at the first failure (nothing after it runs):
#  1. fetch; the commit is origin/<branch>; the default branch is origin/HEAD's
#  2. refuse gitlink (submodule) changes unless --allow-gitlinks
#  3. refuse unless every CI run on the commit succeeded (skip with --no-ci-check)
#  4. refuse unless the merge is a fast-forward, and a worktree on the branch is clean
#  5. push the commit to the default branch
#  6. remove the worktree, delete the local and remote branch
#  7. add a ci watch on the default branch's new head (main CI after the merge)
#  8. delete the ledger row, stop and remove the named worker sessions
# Linear (status Done, the closing comment) and the metrics.md line stay with the supervisor.
#
# Overrides for tests: GH_BIN, CLAUDE_BIN, LEDGER_FILE, WATCH_FILE.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gh=${GH_BIN:-gh}
repo= branch= id= ci_check=1 gitlinks=0
workers=()
while [ $# -gt 0 ]; do
  case $1 in
    --repo) repo=$2; shift 2 ;;
    --branch) branch=$2; shift 2 ;;
    --id) id=$2; shift 2 ;;
    --worker) workers+=("$2"); shift 2 ;;
    --no-ci-check) ci_check=0; shift ;;
    --allow-gitlinks) gitlinks=1; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$repo" ] && [ -n "$branch" ] && [ -n "$id" ] || {
  echo "usage: merge_and_close.sh --repo <path> --branch <branch> --id <ledger id> [--worker <name>]..." >&2; exit 2; }
die() { echo "merge_and_close: $*" >&2; exit 1; }
g() { git -C "$repo" "$@"; }

g fetch -q origin
sha=$(g rev-parse --verify -q "origin/$branch") || die "no origin/$branch (push it first)"
default=$(g symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##') || true
[ -n "$default" ] || default=$(g remote show origin | sed -n 's/.*HEAD branch: //p')
[ -n "$default" ] || die "can't tell the default branch"

if [ $gitlinks -eq 0 ] && g diff --raw "origin/$default" "$sha" | grep -q ' 160000 '; then
  die "the branch changes a gitlink (submodule); check it, then pass --allow-gitlinks"
fi

url=$(g remote get-url origin)
slug=$(printf '%s' "$url" | sed -E 's#^(git@[^:]+:|https?://[^/]+/)##; s#\.git$##')
if [ $ci_check -eq 1 ]; then
  runs=$("$gh" run list --repo "$slug" --commit "$sha" --json conclusion,status,name) \
    || die "gh run list failed"
  printf '%s' "$runs" | python3 -c '
import json, sys
runs = json.load(sys.stdin)
if not runs:
    sys.exit("no CI runs on the commit")
bad = ["%s: %s %s" % (r.get("name"), r.get("status"), r.get("conclusion")) for r in runs
       if r.get("conclusion") != "success"]
if bad:
    sys.exit("CI not green: " + "; ".join(bad))
' || die "CI check failed for $sha (pass --no-ci-check only when CI can't run there)"
fi

g merge-base --is-ancestor "origin/$default" "$sha" || die "not a fast-forward of origin/$default; rebase first"
wt=$(g worktree list --porcelain | awk -v b="refs/heads/$branch" '/^worktree /{w=substr($0,10)} $0=="branch "b{print w}')
if [ -n "$wt" ]; then
  [ -z "$(git -C "$wt" status --porcelain)" ] || die "worktree $wt has uncommitted changes"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$sha" ] || die "worktree $wt isn't at origin/$branch ($sha)"
fi

g push -q origin "$sha:refs/heads/$default"
echo "merged $sha into $default"
if [ -n "$wt" ]; then
  g worktree remove --force "$wt"  # clean (checked above); --force only for submodules
  echo "removed worktree $wt"
fi
g branch -D -q "$branch" 2>/dev/null || true
g push -q origin --delete "$branch" 2>/dev/null || echo "remote branch $branch already gone"

wargs=(); [ -n "${WATCH_FILE:-}" ] && wargs=(-f "$WATCH_FILE")
python3 "$here/watch.py" ${wargs[@]+"${wargs[@]}"} add --note "$slug $default CI after merging $branch" \
  "$id-main-ci" ci "$slug" "$sha" >/dev/null && echo "watching $default CI on $sha ($id-main-ci)"
largs=(); [ -n "${LEDGER_FILE:-}" ] && largs=(-f "$LEDGER_FILE")
python3 "$here/ledger.py" ${largs[@]+"${largs[@]}"} delete "$id" >/dev/null && echo "deleted ledger row $id" \
  || echo "no ledger row $id" >&2
if [ ${#workers[@]} -gt 0 ]; then
  "$here/stop_worker.sh" "${workers[@]}" || true
fi
echo "left for you: Linear status and closing comment, metrics.md line, task file to archive"
