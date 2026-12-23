---
name: supervisor-state
description: Where the supervisor keeps all orchestration state in ~/code/.supervisor so everything can resume - ledger.md rows and stages, editing them with ledger.py (GPU slot grants included), task files, plans and decisions. Load before editing the ledger or a task file, or writing a plan or decision.
---

# Keep state durable

What work exists, its plan, its status and the user's decisions live in Linear
(`linear-tracking`). This skill is the layer under it: what's running right now, and what a
restart needs to recover it.

A session can be interrupted at any moment. Background workers outlive the supervisor, but they can
stop or fail too, and nothing in a worker's context is safe until it's on disk.
So all orchestration state lives on disk, in `~/code/.supervisor/` (not memory, not a repo):

- **`ledger.md`:** one row per live task: one that has a worker, is under review or in CI,
  waits on the user, or has a branch to come back to. Work nobody has started has only its issue.
  - id (`<repo>-<branch>`, unique across repos), `linear` (its Linear issue, `ZOE-n`; a
    default-branch check takes its batch's parent issue), repo, branch, worktree;
  - agent: the type and its background session's name and id (`implementer site-ktor3 dc049bc1`),
    plus `(fable)` or `(sonnet)` where the model isn't the definition's;
  - stage: `planned` | `implementing` | `review N` (reviewer running) | `addressing N`
    (implementer on findings) | `fixing` | `pushed` | `ci` | `awaiting-merge` | `approved` |
    `merging` | `merged` (absorb pending) | `testing` (a test-runner checking the default
    branch after a batch, no branch of its own) | `awaiting-user` (a device session the user
    runs from its checklist) | `blocked` | `stalled (rate limit, resets HH:MM)` |
    `abandoned`, plus `awaiting-approval`
    (a plan waiting for the user) and `reproducing` (a rerun before review) for research
    experiments, as the `research` skill describes;
  - commit: the exact sha under review or CI, which is what may be merged (this is orchestration
    state, not memory, so a hash is fine here);
  - CI run ids;
  - next action.

  Below the table: the agent cap, the GPU slot and merge pre-approvals, and nothing else. Task
  graphs, batches, pending decisions and follow-ups are Linear issues (`linear-tracking`); the
  old sections were archived on 2026-12-12. The SessionStart hook loads the whole ledger
  every session, so it holds only live state. Decisions go in `decisions/<project>.md`, one line
  each, with the date and the issue id, and the ledger keeps a one-line pointer per project.
  When a section below the table passes about 30 lines, move what's settled into that project's
  file. **Update it at every transition,
  before acting on it:** spawning, each report, each review round, a push, CI starting or
  finishing, asking the user, their answer. So a stage means "intended, maybe not finished", and
  every step must be safe to repeat.

  **Edit rows with `ledger.py`**, not sed or Edit. It sits in the orchestrate skill's folder;
  call it by its full path, `~/.claude/skills/orchestrate/ledger.py`. It needs no Read first,
  exits non-zero with a message when the id matches no row or several, refuses `|` and newlines in values, locks
  (`.ledger.md.lock`, failing after 10 s if the holder hangs) so parallel calls don't lose
  updates, and replaces the file atomically:
  ```
  ledger.py add <id> linear=ZOE-<n> repo=<repo> branch=<branch> worktree=<path> agent=implementer stage=implementing next-action="…"
  ledger.py set <id> stage="review 1" commit=<sha> next-action="…"
  ledger.py show <id>
  ledger.py delete <id>
  ledger.py migrate                            # adds columns an older ledger lacks (linear)
  ledger.py gpu --machine mac show              # prints the holder, or none
  ledger.py gpu --machine mac claim <holder>    # exit 2 if someone else holds it
  ledger.py gpu --machine theaterpc release <holder>  # exit 2 if someone else holds it
  ```
  Fields are the column names, case-insensitive, with `-` for spaces (`ci`, `next-action`); an
  empty value stores `—`. `add` creates the ledger if it's missing. The `gpu` commands edit
  a Holder line under `## GPU slot`: one per machine (`- Mac: Holder: <name>.`,
  `- TheaterPC (RTX 3080): Holder: <name>.`), picked with `--machine` (the label's first
  word), which is required while there are several; notes go after the name, in brackets or
  after its full stop. Workers claim or ask for the slot as
  worker-rules says (its GPU slot rule is the workers' side, not repeated in briefs). For the
  roles that ask (reviewers, test-runners, experimenters) the supervisor claims
  (`gpu --machine <m> claim <task id>`) before replying with the grant and releases when they
  say they're done or their report lands. Edit the notes below the table as before. Tests:
  `test_ledger.sh [<copy of a ledger>]` in the same folder, never on the real file.
- **`tasks/<id>.md`:** the brief, the worker's `## Checkpoints`, every `## Report (…)`
  (status, decisions, learnings), review findings (`## Review N (…)`) and CI or test failure
  reports. Workers append their own checkpoints, reports and findings; you write the user's
  decisions there **before** acting on them or spawning the next worker.
  Nothing a later step needs may live only in your context. Finished task files are archived,
  not deleted (`change-lifecycle` step 7).
- **`metrics.md`:** one line per finished task, appended when its task file is archived:
  merged and abandoned tasks, and device sessions. A default-branch check gets none, being
  part of its batch.
  `- <date> <task id>: rounds <n>; findings r1 <h>/<m>/<l>/<nit>, r2 …; CI pushes to green <n>; unplanned follow-ups <n> (<ids>); time <kind, size, model> work <m> min, review <r1>+<r2> min, fixes <m> min, CI <m> min, total <m> min; estimate <what you told the user, or none>`
  (findings by severity per review round; pushes counted up to and including the green one).
  **Time** is wall clock, measured from the spawn, report and CI timestamps (task-file
  checkpoints, `claude agents --json --all`, `gh run view`), not recalled. Mark a value `~`
  when it comes from chat timestamps, and `?` when unknown. `kind, size` makes lines
  comparable: e.g. `reader 4 papers sonnet`, `implementer 950-line diff opus`,
  `fable roundtable opening`. Runs and experiments that aren't tasks (a training run, a
  Fable step, a device session) get a line too, with `time` only.
- **Estimates** (the user, 2026-12-20): before telling the user how long something will take,
  look up comparable `metrics.md` lines and say which estimate is **measured** (the median and
  count of those lines) and which is a **guess** (no comparable lines). After the work
  finishes, its metrics line records the estimate next to the actual, so misses show up.
- **`plans/<project>/`:** the design behind a parent issue, which it names; order and status
  are in the issues. A plan past about 200 lines is split into `overview.md`
  (goal, findings, architecture, batches, decisions, risks: what every task shares) and one
  `<task id>.md` per task or milestone. A brief points at the overview plus its own task's
  file, never "read the whole plan". Smaller plans stay one file, `plans/<project>.md`. Keep
  to two levels: each level is a lookup that relies on a one-line description.
- **`approvals.json`:** the approvals ledger: what the user approved for a worker's step, with
  their exact words, the question, the commit or path, and an expiry. Only
  `orchestrate/approval.py` edits it (`brief-workers`, "Showing a worker that the user approved
  something"); `approval.py list` shows the open entries. Merge pre-approvals stay in the ledger.
- **`environment.md`:** each machine's facts for briefs to point at (`brief-workers`).
- **`decisions/<project>.md`:** the user's decisions and supervisor calls, settled, newest
  first: the local index of the `decision` issues, for briefs. Read the project's
  file when planning or briefing there.
- **`linear-last-sync`, `linear-pending.md`:** when Linear was last read in full, and the saves
  waiting for it to come back (`linear-tracking`, "Sync, and when Linear is down").
- **Worktrees** (`worktrees/<repo>/<branch>`) keep the code, committed or not.

## The board (what the user sees)

Write once, show many times. The ledger is the only place where a task's state is written, and
every view for the user is made from it:

- Three ledger columns are for the user, in plain words: `title`, `plain` (what's happening
  now, and what's next) and `group`. Set them with `ledger.py set <id> title="…" plain="…"` in
  the same call as the stage. A row without a title stays off the board (parked or internal work).
- `## Needs Zoey` in the ledger holds one bullet per open question to the user, or `- none`.
- `orchestrate/board.py` turns that, the live sessions and the usage file into one JSON. It works
  out working, waiting, queued, stuck and "needs you" itself, so nobody writes those.
  `~/code/.supervisor/board.sh` adds the machines and writes `board.json`.
- The status page (an artifact; its slug is in `~/code/.supervisor/plans/board/README.md`) shows
  `board/current` in its database. At a transition the user would notice, run `board.sh` and write
  `board.json` there as it is, with the version of the last write. Never edit the text on the way.
- A new view reads `board.json` or the ledger. It never gets text of its own.
