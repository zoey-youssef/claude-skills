---
name: brief-workers
description: How the supervisor spawns a worker (a background claude session with an explicit model, permission mode and name, the poller included), writes its brief and task file, and gets its report back. Load before spawning, respawning or messaging any worker.
---

# Brief a worker

**Spawn every worker, the poller included, as a background session**, so it shows in the user's
session list (`claude agents`) and survives a restart of the supervisor:

    cd ~/code/.supervisor && claude --agent <type> --model <opus|sonnet|haiku|fable> \
      --permission-mode <the supervisor's mode, normally auto> -n <name> --bg \
      "Brief: ~/code/.supervisor/tasks/<id>.md. <one line: start, resume, or the step to take>"

- **The cwd is `~/code/.supervisor`, not `~/code`:** the SessionStart hook prints the ledger and
  "resume" to every session started in `~/code`, which would make the worker a second
  supervisor. Briefs give absolute paths, so the cwd doesn't matter otherwise.
- **The model and the permission mode are always explicit.** A worker in another mode than the
  supervisor's stalls on prompts nobody sees, and cross-session messages between sessions in
  different modes are held for approval.
- `-n` names the session; it's the worker's address. Implementers, planners, readers and
  experimenters take the task id; reviewers, test-runners and fixers add their role
  (`<id>-review-2`, `<id>-test`, `<id>-fix`), since the implementer's session stays alive beside
  them; the poller is `poller`.
- **The supervisor's session is named `Supervisor`**, the address workers and the poller report
  to: start it with `claude -n Supervisor`, or `/rename Supervisor` first thing on a resume. Only
  one session may carry the name: rename or stop an old one. Workers send their handback with
  `SendMessage` to `Supervisor` and end their turn. A worker idle after its turn wakes when a
  message arrives, so relay with `SendMessage` to its name.
  In-process subagents (spawned with the Agent tool in a session not named `Supervisor`) reach
  it as `main` instead, since `Supervisor` resolves only while a session carries that name.
- **Right after each spawn, subscribe to its next idle** (`SendMessage` to its name with
  `notify_when_idle: true` and no message), and again after each relay. An idle notice with no
  handback means it stopped without reporting (a crash, a rate limit, a full context): read
  `claude logs <id>`, then resume it with a message or respawn it.
- `claude agents --json` lists the sessions (`id`, `name`, `status`, `state`; `--all` adds
  finished ones), `claude logs <id>` shows one's output, `claude stop <id>` stops it and
  `claude rm <id>` removes a finished one from the list (its transcript stays). Stop and remove
  a worker once its task no longer needs it.
- Use the `Agent` tool only for an in-turn helper whose answer you need before you go on (a
  quick `Explore` search), never for a worker with a ledger row.
- **Agent definitions** (`plugins/*/agents/*.md` in `~/code/claude-skills`) hold only each
  role's own rules. The rules workers share live once in the `worker-rules` skill
  (`plugins/supervisor/skills/worker-rules`), which every worker but the poller preloads with
  `skills: [worker-rules]`; the skill's own opening says it's binding and that the agent's
  text wins where they differ, so agent files don't repeat that. Change a shared rule there, not in
  the agents. A new preloaded skill needs its `~/.claude/skills` symlink and a session reload
  before preloading sees it, and a session keeps the skill text it first loaded, so edits reach
  workers only from a new session (until then, briefs say to read the SKILL.md file). If preloading proves unreliable (a worker that doesn't follow or
  can't quote the skill), the fallback is to generate the agent files from a template with the
  shared rules inlined. Only the symlink setup is tested: a `/plugin install` namespaces skills
  (`supervisor:worker-rules`), so `skills: [worker-rules]` may not resolve there.

Each brief contains:
- **Repo and branch:** the absolute repo path and a descriptive working-branch name, e.g.
  `zgal-growable-arrays`. Implementers make their own worktree at
  `~/code/.supervisor/worktrees/<repo>/<branch>` (the supervisor runs from `~/code`, which isn't a git
  repo, so the built-in worktree isolation doesn't apply).
- **Goal and definition of done:** which tests must pass, and which docs to update.
- **Context pointers, not dumps:**
  - the repo's `CLAUDE.md` and the focused docs it links to;
  - the memories that matter, copied or summarised, since workers don't load memory;
  - the decisions the user already made.
- **Shell gotchas worth a line when the task touches them:** the shell is zsh (brace a variable
  before a `:`, `${SHA}:refs/...`; an unmatched glob is an error, not a literal); say
  which exit code decides pass or fail.
- **Constraints:** scope, and anything the user ruled out. Rules every worker already has
  (the `worker-rules` skill: no `git stash`, the GPU slot claim, the gitlink check, commit
  attribution from its own system reminder, the TheaterPC rules) aren't repeated; a brief adds
  only task-specific rules.
- **The report format** in the agent's definition. It's already there; just don't override it.
- **The task file** `~/code/.supervisor/tasks/<id>.md`. Write the brief there first, then pass
  its path. The worker appends checkpoints to it, which is what lets work resume.

**Reports go to the task file, not your context.** Every worker appends its full report to the
**end** of the task file under its own heading, `## Report (<agent>, <sha or date>)` (reviewers
`## Review N (<sha>)`), with the report's sections at `###`. It hands back (SendMessage to `Supervisor`, or `main` if that name doesn't resolve) at most about 10
lines: the status, the commit sha, the verdict or counts, and that heading as the pointer. When
a heading repeats (a rerun), the last one counts. Read the full report only when the handback
isn't enough to decide the next step. Reviewers and test-runners have no Write or Edit tools, so
they append with one quoted heredoc (`cat >> <task file>`), limited to that file. Planners write
only under `~/code/.supervisor/plans/` and to their task file: they write the plan there and
hand back the pointer. Helpers send
their whole result by default, since it's usually text you need right away; ask for the task
file in the brief when it's long.
