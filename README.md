# claude-skills

Skills for [Claude Code](https://claude.com/claude-code), packaged as a plugin marketplace.

## Install

```
/plugin marketplace add zoey-youssef/claude-skills
/plugin install supervisor@claude-skills
/plugin install research@claude-skills
```

Run `/plugin marketplace update claude-skills` to pick up changes.

## Plugins

### supervisor

A supervisor/worker workflow. The main session (run from `~/code`, across all repos) plans,
delegates and owns memory; workers go deep on one task each and are discarded afterwards.

- `orchestrate` skill: the supervisor's core (when to delegate, which model, task graphs for
  parallel work, staying lean) and an index of the skills below, each loaded when its moment
  comes:
  - `brief-workers`: spawning workers as background sessions, briefs (a template, and
    `orchestrate/brief_check.py` to check the paths a brief names exist), task files, handbacks,
    and steps a permission check refused a worker (the user decides, the supervisor runs them), and
    `orchestrate/approval.py`, a ledger of what the user approved: a worker checks an entry against
    the user's own message in the supervisor's transcript before acting on it (not a way past a
    permission check, and not tamper-proof);
  - `linear-tracking`: Linear as the source of truth for what work exists, its task graph,
    status and the user's decisions; whose issues are whose, what each transition saves, and
    acting on the watch job's Linear events;
  - `supervisor-state`: the ledger and `ledger.py`, task files, plans, decisions;
  - `supervisor-resume`: reconciling the ledger with git and CI after a restart;
  - `watches`: waiting on CI, files or schedules through `watch.py` and its launchd job;
  - `change-lifecycle`: implement on a working branch, adversarial review loop, push, green
    CI, ask to merge, absorb learnings, archive the task file with a metrics line, check the
    default branch after a batch merges, look back at a project's end.
- Agents: `planner`, `implementer` and `reviewer` (Opus), `test-runner` and `fixer` (Sonnet),
  `helper` (Haiku, non-technical tasks), and `deliverer` (Haiku, a short session the watch job
  starts to message its events). `orchestrate/watch.py tick`, run every 3 minutes by a
  LaunchAgent (`install_watch_job.sh`), checks every watch (CI, shell conditions, schedules,
  Linear) and wakes the supervisor after a usage limit, without spending tokens until there is
  something to deliver. Implementers work in their own
  worktrees under `~/code/.supervisor/worktrees/<repo>/<branch>`.
- `worker-rules` skill: the rules all workers share (worktrees, checkpoints, git, the GPU slot,
  TheaterPC, the review loop, the handback), written once and loaded first by every agent but the
  deliverer (a first-step line: `skills:` doesn't preload `claude --agent` sessions), so each agent file holds only its role's rules.
- Resumable: what's running now (`ledger.md`, per-task files with checkpoints and reports,
  worktrees) lives in `~/code/.supervisor/`, so a restarted supervisor reconciles it with git and
  CI and re-spawns workers from their checkpoints. `orchestrate/ledger.py` edits ledger rows by
  id and fails loudly when the id matches no row or several (tests: `test_ledger.sh`).
- Windows GPU PC: `orchestrate/winpc` is the only way agents use the PC (status, availability
  flag, sync of an exact commit, runs that print only summary lines and copy logs back, detached
  runs, data copies), over SSH on the LAN; usage and config are in its header (`winpc --help`;
  tests against a stub host: `test_winpc.sh`, and of the PC side: `test_winpc_watcher.ps1`, which
  CI also runs on Windows). `winpc-watcher.ps1` reports on the PC whether the
  user is gaming (Steam, Epic, GOG, fullscreen, GPU use; with nobody signed in, GPU use alone), and
  `install-winpc-watcher.ps1`, run as administrator, sets it up as two tasks: one in the user's
  session that reports, and a SYSTEM one that alone writes the status. winpc grants runs only
  while the status is idle.
- Lean supervisor context: workers append their full reports (reviewers their findings) to the
  task file and hand back about 10 lines; findings reach the implementer by pointer, and each
  review round gets a fresh reviewer on the range-diff.

To have a new `~/code` session print the ledger, add this SessionStart hook to
`~/.claude/settings.json` (it isn't in a plugin `hooks.json`, since the plugin is symlinked rather
than installed). It matches the cwd exactly, so sessions in subdirectories stay quiet:

```json
"hooks": {
  "SessionStart": [{ "hooks": [{ "type": "command", "timeout": 10, "command":
    "f=\"$HOME/code/.supervisor/ledger.md\"; [ \"$(jq -r .cwd)\" = \"$HOME/code\" ] && [ -f \"$f\" ] && { echo \"Supervisor ledger ($f). Load the orchestrate and supervisor-resume skills, reconcile each row with git/gh, then resume:\"; cat \"$f\"; }; exit 0"
  }] }]
}
```

For local development, symlink instead of installing, so edits apply immediately:
`~/.claude/agents/<name>.md` → `plugins/*/agents/<name>.md` and
`~/.claude/skills/<name>` → `plugins/*/skills/<name>`. The links are per file, so a new agent or
skill needs its own link.

### research

Research workflow on top of `supervisor` (install both): agents read papers into a knowledge
base, then design and run experiments that test the papers' claims and record the results back
into it. The knowledge base and experiments live in a separate repo (`~/code/research`), whose
docs define the formats.

- `research` skill: the stages (intake, read, note review, propose, the user's approval, run,
  reproduction by a test-runner, experiment review, absorb) on the supervisor's `change-lifecycle`,
  brief templates (readers, experimenters, question pages, plan reviews, contradiction sweeps),
  reviewer checklists for experiments (criterion fixed in advance, reproducible, numbers match
  the logs), budgets (stop at 2×, ask before downloads past 1 GB), the GPU slot, and when to run
  the contradiction sweep. The KB's own rules (the note, question-page and plan checklists, the
  search order) are in the research repo's docs, reached through its `kb-use` and `kb-write`
  skills.
- `experiment-runs` skill: the supervisor's checklists around one training run (before it starts, at
  the start, at its marks, closing it), with `check_grafana.py`, which fails when a running training
  isn't shown in Grafana or its charts are empty, and `move_finished.py`, which moves a finished
  experiment's data to the server (copy, compare, delete); tests: `test_experiment_runs.sh`.
- Agents: `reader` (Sonnet) loads `kb-write` and writes one note per paper with every claim
  referenced, and lists papers worth reading next without fetching them; `experimenter` (Opus)
  loads `kb-use`, proposes a `plan.md` with its `## Premises` and stops for approval, then runs
  it within the budget and writes `results.json` and `results.md`.
- The supervisor's `planner`, on research work, loads `kb-use` (a skill in `~/code/research`)
  and gives each plan a `## Premises` section, each premise citing a claim id, or marked as a
  prior, or both, checked with `kb.py premises`.
- The user approves which papers are read, each experiment plan, any budget change, and merges.

## Adding a skill

1. Create `plugins/<name>/.claude-plugin/plugin.json` and `plugins/<name>/skills/<name>/SKILL.md`.
2. Add an entry for it to `plugins` in `.claude-plugin/marketplace.json`.
3. Check it with `scripts/check.sh` (see below).

## Checks

`scripts/check.sh` runs every check, prints each failure and exits 1 if any failed:

- `claude plugin validate --strict` on the marketplace and on each plugin (skipped with a
  warning when the `claude` CLI isn't installed, except in CI);
- every `SKILL.md` and agent file has YAML frontmatter that parses, with `name` and
  `description` (quote a value that contains `: `; `claude plugin validate` doesn't catch it);
- every agent's `skills:` entry is a skill directory in the repo, or a skill another repo
  provides that is listed by name in `EXTERNAL_SKILLS` in `scripts/lint.py` (today `kb-use` and
  `kb-write`, from `~/code/research`; their files aren't checked, since CI has only this repo);
- every path cited in skills, agents and this README exists: `~/.claude/skills/<x>/...` and
  `~/.claude/agents/<x>.md` map to the plugin's directory, `orchestrate/...` to that skill's,
  and `<name>` or `*` match any one component (deliberate exceptions go in `PATH_EXCEPTIONS` in
  `scripts/lint.py`; `~/.claude/skills/<x>/...` for a listed external skill isn't checked);
- every skill's tool tests, `plugins/*/skills/*/test_*.sh` (today `test_approval.sh`,
  `test_ledger.sh`, `test_brief_check.sh`, `test_watch.sh` and `test_winpc.sh`), failing if there are none;
- with `--base <ref>` (e.g. `scripts/check.sh --base origin/main`): one version bump per change,
  so every plugin whose files changed since `<ref>` (untracked files included) has a higher
  `version` in its `plugin.json`.

It needs `git`, `python3` with PyYAML and the `claude` CLI. GitHub Actions runs it on every
push and pull request (`.github/workflows/check.yml`, on macOS, where the tools run, with the CLI
pinned from npm; validate needs no login). A pull request, or a push to a working branch, is
checked for bumps against the branch it merges into; a push to `main` against main's previous tip.

## License

[MIT](LICENSE)
