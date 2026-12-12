# Brief template

For implementers, fixers and test-runners; other roles take the fields that fit (research
briefs have their own templates in the `research` skill). Copy the block into the task file
and fill every field. Write `none` rather than dropping one, so a gap is a decision and not an
oversight. Use absolute or `~/` paths, and mark a path the worker creates with `(new)` and one
that isn't on this machine (a phone's, another host's) with `(skip)`, right after the path or
its closing backtick, so `brief_check.py` (see `brief-workers`) can check the rest exist.

~~~markdown
## Brief
- Task: <one line>. Issue: <ZOE-n>. Model: <the definition's, or fable/sonnet and why>.
- Goal: <what and why in a few lines, with the user's decisions that bear on it and their dates>.
- Done when: <the tests that must pass (command, and which exit code decides) and the docs to update>.
- Repo: <absolute path>. Branch: <name> off origin/<default>. Worktree: ~/code/.supervisor/worktrees/<repo>/<branch> (new), or the existing one without `(new)`.
- Files owned: <paths or globs this task may change>.
- Not to touch: <files other tasks own, generated files, the user's checkout; or none>.
- Contracts: <each interface the task honours or provides, with a pointer: the plan's section, the contracts document, file:line; or none>.
- Context: <the repo's CLAUDE.md and the focused docs for the area; the plan's overview plus this task's file; memories that matter, copied or summarised, since workers don't load memory>.
- Environment: ~/code/.supervisor/environment.md (<machine>), plus what's specific to this task: <GPU slot held for it or not, network it needs, git-ignored inputs to copy in; or none>.
- Checks to run: <commands before reporting, and which exit code decides; GPU suites only under the slot>.
- Constraints: <scope, what the user ruled out, shell gotchas the task touches (zsh: brace a variable before a `:`, an unmatched glob is an error); or none>.
~~~

Leave out what the worker already has: the `worker-rules` skill (no `git stash`, the GPU slot
claim, the gitlink check, commit attribution, the TheaterPC rules) and the report format in
its definition.
