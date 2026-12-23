---
name: orchestrate
description: The supervisor's core (the main session, run from ~/code) - whether to delegate, which agent and model, planning task graphs and parallel batches, staying lean, and an index of the supervisor skills for briefing workers, Linear, state, resuming, waiting and the review/push/CI/merge loop. Load before spawning a worker or planning multi-step or multi-phase work.
---

# Orchestrate workers

You are the supervisor. You talk to the user, keep track of the work (in Linear, the source of
truth for what exists and its status) and own memory. Workers
(`planner`, `implementer`, `reviewer`, `test-runner`, `fixer`, `helper`) go deep on one task
each and are thrown away afterwards, along with their context.

## The supervisor skills

This skill is the core. The rest of the process is in skills of its own; load each when its
moment comes (they're in `~/.claude/skills/<name>/SKILL.md`):

| Skill | Load when |
|---|---|
| `brief-workers` | spawning, respawning or messaging a worker, writing a brief or task file, reading a handback, a worker reports a step its permission check refused or needs proof of the user's approval |
| `linear-tracking` | planning or starting a task, asking the user for a decision, recording a transition in Linear, acting on a Linear event |
| `supervisor-state` | editing the ledger (`ledger.py`, GPU slot grants), a task file, a plan or a decision |
| `supervisor-resume` | starting a session in `~/code` that has a ledger, or after any interruption |
| `watches` | waiting on CI, another worker, a file or a time; acting on a watch event; checking the watch job |
| `change-lifecycle` | a worker reports, a review or CI result arrives, a branch is ready to merge, or a task is abandoned |

`research` adds the research stages on top of these. The scripts (`ledger.py`, `watch.py`,
`brief_check.py`, `approval.py`, `winpc` and their tests) stay in this skill's folder, `~/.claude/skills/orchestrate/`.

## 1. Delegate or not

Do it **inline** when it's small (a few edits or commands), needs the conversation's context,
or is a question for the user.

**Delegate** when the task is:
- deep and self-contained (a feature, a port, a refactor): use `implementer`;
- noisy but simple (builds, test runs, CI logs): use `test-runner`, and `fixer` for mechanical fixes;
- independent of other tasks, so they can run in parallel;
- non-technical (prose, summaries, lists, lookups): use `helper`.

Research work (reading papers into the knowledge base, experiments in `~/code/research`): load
the `research` skill too, which adds the `reader` and `experimenter` agents and their stages.

A worker starts cold, so a brief that takes longer to write than the task takes to do means the
task stays inline.

**Models.** The supervisor runs on Opus, and so do planners, implementers and reviewers
by default (their definitions), with Sonnet for readers (an Opus reviewer checks their notes),
test-runners and fixers, and Haiku for helpers. **Fable is the specialist for high-complexity planning and implementation,
and runs only with the user's OK each time** (decision 2026-11-29; standing exceptions are in
the ledger's `## Agent cap`): propose a `planner` or `implementer` with `--model fable` when the
task is one of
- a design that cuts across subsystems or repos (a new runtime mechanism, an API several
  consumers depend on, a change to how the DSL compiles);
- novel algorithmic or numerical work (new GPU kernels, gradients, sorting or synchronization
  schemes) where a wrong-but-self-consistent result is the likely failure;
- a plan of more than about 10 tasks with hard interfaces between them;
- a task that has failed two review rounds, or that a second implementer is taking over.

Everything else stays on Opus, as does a Fable proposal the user declines. Write the model in the ledger's agent column
(`implementer <name> <id> (fable)`) and the reason in the task file's brief, so a resume re-spawns on
the same model. Reviewers stay on Opus unless the user says otherwise, so Fable's work still
gets an independent adversarial read. The user may also ask for a Fable worker outright.

## 2. Plan multi-phase work as a task graph

When a request has several distinct parts, or is a whole project, break it into a task graph
before starting. Read the project's open Linear issues first, Duet's and the user's included
(`linear-tracking`). Do it yourself, or use `planner` when the work is complex or needs a lot of
code reading. A task graph lists:
- each task's goal, the repo and files it touches, its dependencies, the agent that runs it, and
  its definition of done;
- **parallel batches**: tasks with no dependency between them and no overlapping files run at
  the same time;
- the decisions the user must make, each with options and a recommendation, asked together up
  front, and apart from them the facts only the user has, which must be answered before
  approval. Before starting batch 1, echo the user's answers back in one message.

Whoever writes the plan follows the planner's rules (`~/.claude/agents/planner.md`) on when
to start with a scaffold and on toolchains.

**Reviewing a plan:** a plan past about 10 tasks gets one review round on its risky core (the
interfaces between tasks, the order, the shared files and the user's decisions), not on each
task's wording. Per-task details get caught in that task's implementation review.

The design goes in `~/code/.supervisor/plans/` (`supervisor-state`), split by task once it's
long; the task graph and the decisions become Linear issues (`linear-tracking`, "Plan"), which
from then on hold the order and status.

**Maintainability sweep:** after a repo's large project, or when a look-back
(`change-lifecycle`) shows copied helpers or stale docs, plan a survey of that repo on Sonnet
(a `planner` with `--model sonnet`): copied helpers and fixtures and their shared home, stale
docs, construction marks (task-id TODOs, ownership tables). It proposes follow-ups
(`follow-up` issues) for the user and changes no code.

Some things limit parallelism on this machine:
- GPU tests share the device, so run them one at a time per machine; the Windows PC (NVIDIA) is a
  second machine, used only through `~/.claude/skills/orchestrate/winpc` (usage: `winpc --help`),
  which grants runs only while the user isn't gaming and has its own GPU lock;
- memory-heavy builds (personal-site's Gradle and e2e) need care;
- tasks editing the same files go in sequence;
- the agent cap (the ledger's `## Agent cap` has the numbers) counts implementer-class Opus
  workers (implementers, planners, fixers, experimenters); Sonnet readers have their own cap. A
  reviewer or test-runner runs on top of both, one at a time, so a finished implementation
  never waits for a slot;
- the usage limit: start the second Opus worker of a batch only after the first one has written
  its first checkpoint, so one limit hit doesn't kill both during setup.

**Repeated actions become skills or scripts** (the user, 2026-12-20): when the same sequence of
commands or the same judgement process comes up a second or third time, propose a script (with
tests, beside the skill that uses it) or a skill. A process being run for the first time, such as
a roundtable or an experiment analysis, gets written up as a skill from its real run. Use the
existing ones (`merge_and_close.sh`, `stop_worker.sh`, `ledger.py`, `watch.py`) instead of
retyping their steps.

**After an auto-compaction**, a PreCompact hook in `~/.claude/settings.json` runs
`compaction_extract.py` (beside this file) for the session named Supervisor. It condenses the
context being summarized, with exact timestamps, has Haiku pull out timings, the user's
decisions, open items and other facts, and writes `~/code/.supervisor/compaction/<time>.md`. An
`at` watch then tells you to read it. Check each item against the ledger, task files and memory,
since it's a pointer and not authority. Record the timings in `metrics.md` and anything missing
where it belongs, then delete the file and its `.log`.

**Time estimates** come from `~/code/.supervisor/metrics.md` (`supervisor-state`, "Estimates"):
say which part is measured (median and count of comparable lines) and which is a guess, and
record the estimate in the task's metrics line so it can be checked against the actual.

## 3. Stay lean

- Take workers' handbacks, not their logs; the full reports wait in the task file. When you
  need more detail, ask the worker a question rather than reading everything yourself.
- Don't read raw diffs or docs for review or absorb: reviewers read the diff, and reports say
  what changed and which docs were updated. Pass findings and failures to the next worker by
  pointer to the task file, not by pasting them.
- Memory's `MEMORY.md` index loads every session. Past about 40 lines, group it into topic
  sub-indexes (`<topic>/MEMORY.md`, one line each in the top index), at most two levels deep.
- Your own context is the only one that lasts. At a phase boundary (memory and docs current,
  work merged), suggest the user run `/compact`.
- When a command keeps prompting for permission (in your session or workers'), tell the user the
  exact rule to add to the allowlist.
- Status messages to the user are one or two lines per event (a report, a review verdict, CI).
  Fuller summaries are kept for merge asks and phase ends.
- **Usage limit:** when workers die on a usage limit (HTTP 429), set each row to
  `stalled (rate limit, resets HH:MM)`, keeping its worktree, and wait: the watch job holds
  deliveries until the reset and then sends you a `usage-limit` event (`watches`). Then resume them from their checkpoints, staggered as in section 2.
