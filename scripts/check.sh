#!/usr/bin/env bash
# Checks the marketplace: manifests, frontmatter, agents' skills, cited paths, the tool tests and
# version bumps. Runs every check, prints each failure, then exits 1 if any failed.
# Usage: scripts/check.sh [--base <ref>]
#   --base <ref>  also require a version bump in every plugin whose files changed since <ref>
#                 (from its merge base with HEAD to the working tree, untracked files included).
#                 CI passes the branch a PR or working branch merges into, or main's previous tip.
# Needs: bash, git, python3 with PyYAML, and the claude CLI (`claude plugin validate`; skipped
# with a warning when it's missing, except in CI, where that's a failure).
set -u

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root" || exit 1
base=""
while [ $# -gt 0 ]; do
    case "$1" in
        --base) [ $# -ge 2 ] || { echo "--base needs a ref" >&2; exit 2; }; base="$2"; shift 2 ;;
        -h | --help) sed -n '2,9p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
    esac
done

failed=()
# run <check name> <command...>: runs one check, records it if it fails
run() {
    local name="$1"
    shift
    echo "== $name"
    "$@"
    local got=$?
    if [ "$got" -ne 0 ]; then
        echo "FAILED: $name (exit $got)"
        failed+=("$name")
    fi
}

validate() {
    if ! command -v claude >/dev/null 2>&1; then
        if [ -n "${CI:-}" ]; then
            echo "FAIL: the claude CLI isn't installed, so claude plugin validate can't run"
            return 1
        fi
        echo "SKIPPED: the claude CLI isn't on PATH, so claude plugin validate didn't run" \
            "(npm install -g @anthropic-ai/claude-code)"
        return 0
    fi
    local status=0 dir plugins=(plugins/*/)
    for dir in . "${plugins[@]}"; do
        claude plugin validate --strict "$dir" >"${TMPDIR:-/tmp}/check-validate.$$" 2>&1 \
            || { cat "${TMPDIR:-/tmp}/check-validate.$$"; status=1; }
    done
    rm -f "${TMPDIR:-/tmp}/check-validate.$$"
    [ "$status" -eq 0 ] && echo "ok:   marketplace and ${#plugins[@]} plugins"
    return "$status"
}

tool_test() {
    local log status
    log="$(mktemp)"
    bash "$1" >"$log" 2>&1
    status=$?
    if [ "$status" -eq 0 ]; then echo "ok:   $1 ($(tail -n 1 "$log"))"; grep '^SKIPPED' "$log"; else grep -v '^ok:' "$log"; fi
    rm -f "$log"
    return "$status"
}

run "claude plugin validate" validate
run "frontmatter" python3 scripts/lint.py frontmatter
run "agents' skills" python3 scripts/lint.py skills
run "cited paths" python3 scripts/lint.py paths
# Every skill's tool tests; a glob that matches nothing is a failure, not a silent pass.
tests=()
for t in plugins/*/skills/*/test_*.sh; do [ -f "$t" ] && tests+=("$t"); done
if [ ${#tests[@]} -eq 0 ]; then
    run "tool tests" sh -c 'echo "FAIL: no plugins/*/skills/*/test_*.sh found"; exit 1'
fi
for t in "${tests[@]}"; do
    run "$(basename "$t")" tool_test "$t"
done
if [ -n "$base" ]; then
    run "version bumps since $base" python3 scripts/lint.py versions "$base"
else
    echo "== version bumps: SKIPPED (no --base given)"
fi

if [ ${#failed[@]} -gt 0 ]; then
    echo
    echo "${#failed[@]} check(s) failed: $(printf '%s; ' "${failed[@]}")"
    exit 1
fi
echo
echo "all checks passed"
