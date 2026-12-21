#!/bin/bash
# Tests for merge_and_close.sh and stop_worker.sh in scratch repos, with gh and claude stubbed.
# Exit 0 when every check passes.
set -u
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE  # under rebase --exec these point at the real repo
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0
pass() { echo "ok: $1"; }
fail() { echo "FAIL: $1"; fails=$((fails + 1)); }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# Stubs. gh answers from $tmp/ci (one JSON array); claude lists $tmp/agents.json and logs calls.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOF'
#!/bin/sh
cat "$STUB_DIR/ci"
EOF
cat > "$tmp/bin/claude" <<'EOF'
#!/bin/sh
case $1 in
  agents) cat "$STUB_DIR/agents.json" ;;
  *) echo "$@" >> "$STUB_DIR/claude.log" ;;
esac
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/claude"
export STUB_DIR=$tmp GH_BIN=$tmp/bin/gh CLAUDE_BIN=$tmp/bin/claude
export LEDGER_FILE=$tmp/ledger.md WATCH_FILE=$tmp/watches.json

setup() {  # a bare remote "origin" with main, a clone, and a worktree on branch feat
  rm -rf "$tmp/remote.git" "$tmp/clone" "$tmp/wt" "$tmp/claude.log"
  git init -q --bare -b main "$tmp/remote.git"
  git clone -q "$tmp/remote.git" "$tmp/clone" 2>/dev/null
  git -C "$tmp/clone" commit -q --allow-empty -m base
  git -C "$tmp/clone" push -q origin main
  git -C "$tmp/clone" remote set-head origin main
  git -C "$tmp/clone" worktree add -q -b feat "$tmp/wt"
  echo x > "$tmp/wt/f"; git -C "$tmp/wt" add f; git -C "$tmp/wt" commit -q -m feat
  git -C "$tmp/wt" push -q origin feat
  echo '[{"conclusion":"success","status":"completed","name":"check"}]' > "$tmp/ci"
  echo '[{"id":"a1","name":"rdr"},{"id":"b2","name":"other"}]' > "$tmp/agents.json"
  rm -f "$LEDGER_FILE" "$WATCH_FILE"
  python3 "$here/ledger.py" -f "$LEDGER_FILE" add t1 repo=x branch=feat stage=ci >/dev/null
}
run() { "$here/merge_and_close.sh" --repo "$tmp/clone" --branch feat --id t1 "$@" > "$tmp/out" 2>&1; }
main_sha() { git -C "$tmp/remote.git" rev-parse main; }
feat_sha() { git -C "$tmp/clone" rev-parse origin/feat; }

# 1. the happy path
setup; f=$(feat_sha)
if run --worker rdr; then pass "happy path exits 0"; else fail "happy path: $(cat "$tmp/out")"; fi
[ "$(main_sha)" = "$f" ] && pass "main fast-forwarded" || fail "main not at the branch"
[ ! -d "$tmp/wt" ] && pass "worktree removed" || fail "worktree still there"
git -C "$tmp/remote.git" rev-parse -q --verify feat >/dev/null && fail "remote branch kept" || pass "remote branch deleted"
git -C "$tmp/clone" rev-parse -q --verify refs/heads/feat >/dev/null && fail "local branch kept" || pass "local branch deleted"
grep -q "\"$f\"" "$WATCH_FILE" && pass "main CI watch on the merged sha" || fail "no watch"
python3 "$here/ledger.py" -f "$LEDGER_FILE" show t1 >/dev/null 2>&1 && fail "ledger row kept" || pass "ledger row deleted"
grep -q "^rm a1" "$tmp/claude.log" && ! grep -q "b2" "$tmp/claude.log" && pass "only the named worker stopped" || fail "worker stop: $(cat "$tmp/claude.log" 2>/dev/null)"

# 2. red CI stops before the push
setup; before=$(main_sha)
echo '[{"conclusion":"failure","status":"completed","name":"check"}]' > "$tmp/ci"
run && fail "red CI exits 0" || pass "red CI refused"
[ "$(main_sha)" = "$before" ] && [ -d "$tmp/wt" ] && pass "nothing changed on red CI" || fail "red CI changed state"

# 3. no runs is not green
setup; echo '[]' > "$tmp/ci"
run && fail "no CI runs exits 0" || pass "no CI runs refused"

# 4. --no-ci-check skips gh
setup; echo 'not json' > "$tmp/ci"
run --no-ci-check && pass "--no-ci-check merges" || fail "--no-ci-check: $(cat "$tmp/out")"

# 5. not a fast-forward
setup; before=$(main_sha)
git -C "$tmp/clone" checkout -q main; git -C "$tmp/clone" commit -q --allow-empty -m other
git -C "$tmp/clone" push -q origin main; before=$(main_sha)
run && fail "non-fast-forward exits 0" || pass "non-fast-forward refused"
[ "$(main_sha)" = "$before" ] && pass "main untouched on non-fast-forward" || fail "main moved"

# 6. a dirty worktree stops before the push
setup; before=$(main_sha); echo y > "$tmp/wt/g"
run && fail "dirty worktree exits 0" || pass "dirty worktree refused"
[ "$(main_sha)" = "$before" ] && [ -f "$tmp/wt/g" ] && pass "dirty worktree kept, main untouched" || fail "dirty state lost"

# 7. a gitlink change is refused unless allowed
setup; before=$(main_sha)
mkdir "$tmp/wt/sub"  # an uninitialised submodule: a clean worktree
git -C "$tmp/wt" update-index --add --cacheinfo 160000,$(git -C "$tmp/wt" rev-parse HEAD),sub
git -C "$tmp/wt" commit -q -m gitlink; git -C "$tmp/wt" push -q origin feat
run && fail "gitlink exits 0" || pass "gitlink refused"
[ "$(main_sha)" = "$before" ] && pass "main untouched on gitlink" || fail "main moved on gitlink"
run --allow-gitlinks && pass "--allow-gitlinks merges" || fail "--allow-gitlinks: $(cat "$tmp/out")"

# 8. without the file overrides (the real default paths, under a scratch HOME); bash 3.2 + set -u
#    once failed here on an empty argument array, after the push
setup; f=$(feat_sha)
mkdir -p "$tmp/home/code/.supervisor"
python3 "$here/ledger.py" -f "$tmp/home/code/.supervisor/ledger.md" add t1 repo=x branch=feat stage=ci >/dev/null
if env -u LEDGER_FILE -u WATCH_FILE HOME="$tmp/home" "$here/merge_and_close.sh" --repo "$tmp/clone" --branch feat --id t1 > "$tmp/out" 2>&1; then
  pass "default paths exit 0"; else fail "default paths: $(cat "$tmp/out")"; fi
grep -q "\"$f\"" "$tmp/home/code/.supervisor/watches.json" 2>/dev/null && pass "default-path watch added" || fail "no default-path watch"
python3 "$here/ledger.py" -f "$tmp/home/code/.supervisor/ledger.md" show t1 >/dev/null 2>&1 && fail "default-path ledger row kept" || pass "default-path ledger row deleted"

# 9. stop_worker.sh: an unknown name exits 1
setup
"$here/stop_worker.sh" nobody >/dev/null && fail "unknown worker exits 0" || pass "unknown worker exits 1"
"$here/stop_worker.sh" rdr >/dev/null && pass "known worker exits 0" || fail "known worker failed"

echo "$fails failure(s)"
[ $fails -eq 0 ]
