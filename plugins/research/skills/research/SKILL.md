---
name: research
description: How the supervisor runs research work in ~/code/research - paper intake, reader tasks that write knowledge-base notes, note review, experiment proposals the user approves, experimenter runs, and recording results back into the knowledge base. Load together with orchestrate (and the supervisor skills it indexes, as each is needed) before reading papers, searching the knowledge base, or proposing or running an experiment.
---

# Research workflow

This skill adds research stages to the supervisor's change lifecycle; it doesn't replace it.
Load `orchestrate` too, and the skills it indexes as each is needed: the ledger and task files
(`supervisor-state`), resuming (`supervisor-resume`), briefs (`brief-workers`) and the review
loop, push, CI and merge (`change-lifecycle`) work exactly as there, as does planning in Linear
(`linear-tracking`). What differs is the agents (`reader`, `experimenter`), the review checklists,
two user checkpoints, and budgets.

The knowledge base (KB) and experiments live in the research repo, `~/code/research`
(github.com/zoey-youssef/research, public, default branch `main`). Its
`CLAUDE.md` and `docs/` hold every KB rule, each in one place: `docs/knowledge-base.md`
(formats: notes, claim ids, links, question pages, generated blocks, the `kb.py` CLI),
`docs/kb-use.md` (searching, citing, checking claims, Premises), `docs/kb-review.md` (the note,
plan and question-page checklists, the contradiction sweep), `docs/intake.md` (choosing papers,
fetching, PDF storage, reading big PDFs) and `docs/experiments.md` (layout, `plan.md`,
`results.json`, reproducibility). Two skills in that repo route to them: `kb-use` (finding,
citing, planning on the KB) and `kb-write` (notes, question pages, their reviews). Workers load
those; this skill holds only the orchestration (stages, queues, briefs, budgets) and doesn't
restate a KB rule. Where it seems to disagree with the repo's docs, the docs win, and the
difference is a bug to fix here.

Below, `kb.py` is the KB CLI at the repo root (`docs/knowledge-base.md`, "Tools"), run from
the repo or worktree root. It and the other tools exist; if the repo's `CLAUDE.md` ever lists
one as not written yet, follow that format by hand, as it says.

## 1. Stages and checkpoints

| Stage | Who | Branch | Ends with |
|---|---|---|---|
| 1. Intake | supervisor, user | — | the user picks the papers, or a research worker nominates them (§2) |
| 2. Read | `reader` | `paper-<id>` (`papers-<topic>` for several) | `## Report (reader, <sha>)`, ready-for-review |
| 3. Note review | `reviewer`, note checklist (`docs/kb-review.md`) | same | clean, then push, CI, user's merge |
| 4. Propose | `experimenter`, propose mode | `exp-<slug>` | `## Report (experimenter, <sha>)`, `### Status: awaiting-approval` |
| 5. Approve | **user** | same | approval written to the task file |
| 6. Implement | `experimenter`, run mode | same | code and smoke committed, `## Report (experimenter, <sha>)`, `### Status: code-ready` |
| 6a. Code review | `reviewer`, experiment code checklist (§4) | same | clean: `## Code review clean (<sha>)` in the task file |
| 6b. Run and record | `experimenter`, run mode | same | `## Report (experimenter, <sha>)`, ready-for-review |
| 7a. Reproduce | `test-runner`, reproduction brief (§3) | same | `## Report (test-runner, repro <sha>)`: the rerun reproduces, as `docs/experiments.md` "Reproducing" defines it |
| 7b. Experiment review | `reviewer`, experiment checklist (§4), given the 7a report | same | clean, then push, CI, user's merge |
| 8. Absorb | supervisor | — | as `change-lifecycle` step 7, plus §7 |

Reviewers never run anything (their only write is the findings append): they judge
reproducibility from the test-runner's 7a report and the committed results and logs. What binds
results to code is `results.json`'s `inputs` fingerprint, not the commit sha
(`docs/experiments.md`, "Branch rewrites"), so a 7a report stays valid for any later head whose
`inputs` and `results.json` are unchanged. A new commit that changes either (compare with
`git rev-parse HEAD:experiments/<id>/<path>` against the ids the 7a report lists) means a new 7a
run before the re-review. Results with `exploratory: true` skip 7a: they can't be reproduced,
and `kb.py check` exempts them from the `inputs` comparison. That's safe because their verdicts
may only be `inconclusive` (`kb.py check` enforces it), so they can't make a note `verified`.

**The user decides:**
- which papers are read: they supply arXiv ids, URLs or local PDFs, or ask for a search
  (stage 1). The one exception is papers a research worker nominates to fill a gap its task
  depends on (§2), which the supervisor queues without asking. Readers list "papers worth
  reading next" but never fetch them unasked;
- each experiment's `plan.md` before it runs (stage 5): show them the hypothesis, the claim ids
  under test, the success criteria, the reproduction tolerances, and the budget (`gpu`,
  `budget_wall_min`, `budget_downloads_mb`), verbatim from `plan.md`. The budget covers the run
  plus the 7a reproduction (§5), so say it's the doubled figure;
- any budget change: more than 2× the wall clock, GPU use not in the plan, downloads past 1 GB
  in total that the approved plan doesn't cover (asked before the download starts);
- merges, as always.

Notes don't need the user's approval: the adversarial note review replaces it, and the user
sees the note at merge.

**Task ids** are `research-<branch>`, e.g. `research-paper-bridson2007poisson`. Worktrees are
`~/code/.supervisor/worktrees/research/<branch>`, as for any repo.

**Ledger stages:** the `supervisor-state` stages, plus `awaiting-approval` (a `plan.md` waiting for the
user; next action "ask the user"), `code-review N` (the experiment's code is under review
before its full run) and `reproducing` (the 7a test-runner is rerunning the experiment). The propose, run and abandon modes of one experiment share a task id, branch and
task file; each is a fresh `experimenter` spawn. Transitions:
- spawning the propose run: `implementing` (agent `experimenter <id>`);
- its report with `### Status: awaiting-approval`: `awaiting-approval`, commit = its head sha;
  run the plan review (§3) on the proposal, its findings going back to the experimenter as an
  `addressing N` round on the propose run, then ask the user, in chat and as a
  `waiting-on-zoey` comment on the experiment's issue (a budget with downloads over 1 GB is
  approved as `linear-tracking`, "What a comment can authorize", says);
- the user approves (as proposed or with changes): write `## User approval (<sha>)` and the run
  brief to the task file, then set `implementing` and spawn the run;
- the user rejects the plan: write `## Brief (abandon)` with the reason, set `implementing` and
  spawn the experimenter, which sets `status: abandoned`; the plan then goes through review and
  merge like any change, since abandoned plans stay in the repo. Dropping the branch instead is
  `change-lifecycle`'s "abandoning a task", with the user's OK;
- the run's report with `### Status: code-ready`: `code-review N`, commit = its head sha, and
  spawn the reviewer with the experiment code checklist (§4) before any full run or GPU time.
  Findings go back to the experimenter (`addressing N`, its fixes end at `code-ready` again);
  the `change-lifecycle` review-round cap applies. Clean: write `## Code review clean (<sha>)` to the
  task file, set `implementing` and resume the experimenter, which then runs. A fix that changes
  `src/`, `run.sh` or `requirements.txt` after the full run started goes through a code review
  of that diff before its results count;
- the run's ready-for-review report: `reproducing`, commit = its head sha, and spawn the 7a
  test-runner (granting the GPU slot first with `gpu: yes`, released when its report lands);
  its report: `review N`, as `change-lifecycle` step 2 (exploratory results go straight to
  `review N`). A 7a report that stopped over budget (`### Result: fail`, reason over-budget) sets
  `blocked` and asks the user instead, since raising the reproduction's share is their call;
  it doesn't count as a repro report for the resume and reuse rules below;
- the abandon run's ready-for-review report: `review N`, with the abandon checklist (§4);
- `addressing N` on an experiment's results review: once the experimenter's report for the new head is
  ready-for-review, go to `reproducing` if the head's `inputs` or `results.json` differ from the
  last 7a report's, then `review N+1`; otherwise straight to `review N+1`.

**Resuming** follows `supervisor-resume`, with `reader` and `experimenter` in place of `implementer`
in the report greps (`## Report (reader|experimenter, <first 7 chars of HEAD>`). At
`awaiting-approval`, check the task file for the approval of the head commit
(`grep -n '^## User approval (<first 7 chars of HEAD>' <task file>`): if it's there, set
`implementing` and spawn the run; otherwise re-ask the user. At `code-review N`, a clean review is
`grep -n '^## Code review clean (<first 7 chars of HEAD>' <task file>`: if it matches, set
`implementing` and resume the run; otherwise go on as `supervisor-resume` does for `review N`. At `reproducing`, the 7a run is
done when `grep -n '^## Report (test-runner, repro <first 7 chars of HEAD>' <task file>`
matches a report that finished (not one stopped over budget): go to `review N`; otherwise spawn
a fresh 7a test-runner. The `repro` in the heading keeps it from passing for a CI report at `ci`.
Wherever `supervisor-resume` would go to `review N` or `N+1` for a run-mode experiment whose results aren't
exploratory, go to `reproducing` instead unless a repro report's `inputs` and
`results.json` ids equal HEAD's.

## 2. Intake (stage 1)

Who picks papers, the nomination rule and its caps (3 per task, 3 per chain, open access only),
re-reads, PDF storage (a new intake's folder is `papers/<note id>/`; some older ones are named
by arXiv id) and licensing are `docs/intake.md`, "Choosing papers", "Storing PDFs" and
"Licensing". The queue is `to-read` issues in Linear's "Knowledge Base & Research Tooling"
project (`linear-tracking`, "Papers", has the statuses; In Progress with a reader, Done once
its notes merge). One issue may hold a group of related papers; if the user approves
only some, the rest move to an issue of their own. What the supervisor does:
- **User-supplied** arXiv id, URL or local PDF: file it in Todo (the user's pick) and name it in a
  reader's brief.
- **Search on request:** run the intake tool's search mode yourself (it lists candidates and
  downloads nothing), file the candidates in Backlog, show the user the list, and brief a
  reader with the ones they pick or move to Todo.
- **Nominations** (`### Papers to pull` in a research worker's report, or a message mid-task):
  check the KB (§6), then file them in Backlog and brief a reader without asking the user, within
  the caps; record each pull's chain root in the reader's brief. Past the caps, or without an
  open-access copy, the papers go to the user as a choice (Backlog). The next summary to the
  user lists what was pulled and why.
- **Already in the KB** (§6): brief a re-read only if the user asks, and say in the brief to
  keep the existing claim ids.

## 3. Brief templates

Write the brief to the task file (`brief-workers`), then spawn with its path. Rules every worker
already has (worker-rules: commit attribution, no push before a clean review, the waiting rules)
stay out of the templates, and so do the KB's rules: the templates name the skill to load
(`kb-write` to write or review a note or a question page, `kb-use` to search, cite or plan) and
the doc sections that decide, never restate them.

**Reader** (its definition loads `kb-write`):
```
# research-paper-<id>
## Brief
- Task: read <paper: arXiv id | URL | ~/code/research/papers/<note id, or arXiv id for an older note>/paper.pdf> into kb/papers/<id>.md, status by docs/knowledge-base.md "Statuses" (`read`, or `verified` on a re-read where it says so).
- Repo: /Users/zyoussef/code/research, branch paper-<id> off origin/main, worktree ~/code/.supervisor/worktrees/research/paper-<id>.
- Note id: <predicted by docs/knowledge-base.md "Paper ids"; a suggestion the reader checks and reports on>.
- Focus: <what the user cares about, e.g. "the claims an O(N) NumPy implementation can test">; or "general". In words, never assumption ids (docs/intake.md "Reader tasks").
- Related notes already in the KB: <ids from §6, or none>.
- Existing note: <none | re-read: keep claim ids, add new ones after the last>.
- Done when: `kb-write`'s "A paper note" steps are done, the note meets docs/kb-review.md "Note checklist", kb.py check and kb.py index --check exit 0, committed, report in this file.
## Rules
- PDFs stay under ~/code/research/papers/ (docs/intake.md "Storing PDFs"), never committed. Don't fetch papers beyond the ones above; list them under "Papers worth reading next".
## Checkpoints
```

**Experimenter, propose mode** (its definition loads `kb-use`):
```
# research-exp-<slug>
## Brief
- Mode: propose.
- Task: propose an experiment testing <claim ids, e.g. bridson2007poisson#C1, #C3; none withdrawn>. Name claims, never assumption ids (the plan's `assumptions` are derived from the claims' lists).
- Repo: /Users/zyoussef/code/research, branch exp-<slug> off origin/main, worktree ~/code/.supervisor/worktrees/research/exp-<slug>.
- Constraints: <CPU only | GPU allowed (needs the slot at run time)>, budget ceiling <budget_wall_min, budget_downloads_mb>, ci_smoke <true | false>, domain repo <none | repo + what it must provide>.
- Done when: experiments/<YYYY-MM-DD>-<slug>/ is scaffolded and its plan.md is complete per docs/experiments.md (status: proposed, approved: empty), with its `assumptions` covering every assumption the tested claims use, `## Method` saying how each is met (or broken on purpose) and listing the planned correctness checks, a `## Premises` section (docs/kb-use.md "Premises") that `python3 kb.py premises <plan.md>` passes with exit 0, a budget covering the run plus the supervisor's reproduction run, kb.py check and kb.py index --check exit 0, committed, report with Status: awaiting-approval.
## Rules
- Scaffold with `kb.py new experiment <slug>` and commit the scaffold untouched; write plan.md, plus the INDEX.md and Experiments blocks kb.py index regenerates from it: no experiment code, no runs, no downloads.
## Checkpoints
```

**Experimenter, run mode** (same task file; add below the propose report):
```
## User approval (<sha of the approved plan.md commit>)
- Approved by the user on <date>: <verbatim, or "as proposed">. Changes requested: <none | …>.

## Brief (run)
- Mode: run. Resume the worktree from the checkpoints above.
- First commit: fill `approved: <user> <YYYY-MM-DD>` and set `status: approved` in plan.md, plus only the changes the User approval section requests and what kb.py index regenerates.
- GPU: <not allowed | allowed under the GPU slot, asked for as worker-rules says>.
- Code review: implement and commit the code and the smoke first, then stop with `### Status: code-ready`. Run the full experiment (and take GPU time beyond the smoke) only after `## Code review clean (<HEAD sha7>)` is in this file.
- Waiting on a TheaterPC run: as §5 says.
- Setup gotchas: `python -u` so logs aren't buffered; pin the full resolved dependency set in `requirements.txt` (`uv pip freeze`), not just the top-level packages; ale-py only in the experiment's venv; a resizer named "area" isn't necessarily cv2 `INTER_AREA`, so compare at native size (docs/experiments.md); make each correctness check able to fail (a check true by construction proves nothing).
- Done when: results.json passes kb.py check (including its `inputs` against HEAD), results.md matches it (`## Reproduce` restating plan.md's tolerances, `## Checks` reporting the correctness checks in `src/checks/`, which run first in both modes and pass), plan.md has `status: done`, the tested notes' statuses follow the `verified` rule in docs/knowledge-base.md "Statuses", kb.py index has regenerated the backlinks, the smoke mode runs in under a minute, committed, report with Status: ready-for-review.
```

**Experimenter, abandon mode** (same task file, when the user rejects the plan):
```
## Brief (abandon)
- Mode: abandon. Resume the worktree from the checkpoints above.
- Reason: <the user's words>.
- Done when: plan.md has `status: abandoned` and the reason under `## Method`, kb.py index has regenerated INDEX.md and the Experiments blocks, kb.py check and kb.py index --check exit 0, committed, report with Status: ready-for-review.
```

The task file's last `## Brief…` heading is the current one, so an experimenter told only
"resume" picks the run mode.

**Test-runner, reproduction (stage 7a):** "Clone the research repo into
`$TMPDIR/research-repro-<slug>-<sha7>`, removing that directory first if it exists
(`git clone --branch exp-<slug> ~/code/research <dir>`, then `git -C <dir> checkout <sha>`; the
branch needn't be pushed, since worktree branches live in the main repo's refs). Check that the
committed `results.json` `inputs` equal `git rev-parse HEAD:experiments/<id>/<path>` for `src`,
`run.sh` and `requirements.txt` (for a missing or empty `src/`, git's empty-tree id
`4b825dc642cb6eb9a060e54bf8d69288fbee4904`, as `docs/experiments.md` says). Run
`experiments/<id>/run.sh --smoke`, then reproduce in place in the clone as
`docs/experiments.md` "Reproducing" says (the full `experiments/<id>/run.sh`, compared with
`git show HEAD:experiments/<id>/results.json` using `plan.md`'s tolerance lines, then
`git restore` and `git clean` the outputs). Budget: the reproduction's share of the plan's
budget (`plan.md` `## Budget`), with the stops in the skill's §5: report `### Result: fail` with
the reason over-budget instead of going on. <With gpu: yes: You hold the GPU slot, granted for
this run; don't ask for it.>
Report under `## Report (test-runner, repro <sha>)`: the `inputs` ids and the `results.json`
blob id (`git rev-parse HEAD:experiments/<id>/results.json`), each criterion's recorded and
rerun verdict, each toleranced metric's recorded and rerun value against its tolerance, the
other metrics as informational, wall clock and downloads spent, and reproduces yes or no. Then
remove the clone." With `gpu: yes`, set the slot's `Holder:` to the task id before spawning,
and release it when the repro report lands.

**TheaterPC variant** (an experiment that runs on TheaterPC): instead of the `$TMPDIR` clone,
`git bundle` the branch at `<sha>`, copy it over, clone it on the PC under `D:\research`,
check the `inputs` and run the smoke and the full `run.sh` there, then compare with the
committed `results.json` as above. The research repo's `docs/experiments.md` "TheaterPC"
section has the commands and the Windows gotchas; point the brief at it rather than restating
them. Wait on the run as §5 says.

**Reviewer:** the `change-lifecycle` reviewer brief, plus the checklist, and "where judging it
needs a paper the KB lacks, list it under `### Papers to pull` instead of guessing":
- a note or a question page: "load `kb-write` and apply docs/kb-review.md's <Note | Question-page>
  checklist". For a note, give the PDF path and the page renders the reader left in
  the paper's `<main>/papers/<note id, or arXiv id for an older note>/pages/`;
- an abandoned plan or an experiment: "apply the <abandoned plan | experiment code | experiment>
  checklist in `~/.claude/skills/research/SKILL.md` §4". For an experiment, give the 7a
  report's heading;
- a plan that draws on the research (an experiment's `plan.md`, a planner's plan): the
  plan-review brief below.

**Question page** (an `implementer` on Opus: a wrong synthesis feeds every plan that cites it;
reviewed with the reviewer brief above):
```
# research-question-<slug>
## Brief
- Task: write the question page kb/questions/<slug>.md answering "<question>". Model: opus.
- Goal: <why the question matters now, with the user's decisions and dates; what "What it means for us" should speak to, in words the public page may carry>.
- Done when: `kb-write`'s "A question page" steps are done; the page meets docs/kb-review.md "Question-page checklist" (a phone-width screenshot attached to the report); `python3 kb.py check` and `python3 kb.py index --check` exit 0; the report lists the claims the page wanted and the KB lacks (`paper:` gaps as `### Papers to pull`, not fetched).
- Repo: /Users/zyoussef/code/research. Branch: question-<slug> off origin/main. Worktree: ~/code/.supervisor/worktrees/research/question-<slug> (new).
- Files owned: kb/questions/<slug>.md, and what `python3 kb.py index` regenerates.
- Not to touch: notes (report an error in one, don't fix it), other pages, tools, docs.
- Contracts: docs/knowledge-base.md "Questions"; docs/kb-use.md "Writing a question page".
- Context: the repo's CLAUDE.md; load `kb-write` and `kb-use`; the area pages the page lists; the newest sweep record under ~/code/.supervisor/plans/res/kb-sweeps/ (contradictions and `different setting` pairs); <private context the page may draw on, and what it must not show>.
- Environment: ~/code/.supervisor/environment.md (mac); PDFs under /Users/zyoussef/code/research/papers/ for checking a claim against its page.
- Checks to run: the two commands above; the phone-width screenshot.
- Constraints: don't fetch papers; paraphrase, the repo is public; <research holds the user has set, or none>.
```

**Plan review** (a `reviewer` on a plan with `## Premises`. For an experiment plan, the
supervisor runs it on the proposal before asking the user at stage 5, still at
`awaiting-approval` (§1); for any other research plan, before the plan goes to the user):
```
## Brief (plan review <N>)
- Task: review the premises of <plan path> (<task id>). Model: opus (the definition's).
- Goal: nothing the plan rests on is implicit, too broad for its claim, or false in our setting.
- Done when: findings appended under `## Review <N>`, each with the premise, the claim id or prior, and what is wrong.
- Repo: /Users/zyoussef/code/research, read only (run `kb.py` from the main checkout, or the plan's worktree for a branch's notes). Branch: none. Worktree: none of its own.
- Files owned: none (the findings append only). Not to touch: the plan and every repo.
- Contracts: docs/kb-use.md "Premises"; docs/kb-review.md "Plan checklist".
- Context: load `kb-use`; the plan; its task file's brief.
- Environment: ~/code/.supervisor/environment.md (mac); no GPU.
- Checks to run: `python3 kb.py premises <plan path>` (report its exit code and warnings), then the plan checklist item by item.
- Constraints: don't fetch papers: a gap that needs one goes under `### Papers to pull`.
```

**Contradiction sweep** (an `implementer` on Opus that wrote and reviewed none of the notes
in the sweep; when, §7):
```
# research-kb-sweep-<YYYY-MM-DD>
## Brief
- Task: run the contradiction sweep over the research KB's notes read since <since date> and label its candidate pairs. Model: opus (implementer-class: you write one record file; you change no repo).
- Goal: find claims in different notes that contradict each other, so plans and question pages don't rest on one side of a conflict nobody noticed (user, 2026-12-06). Report the yield plainly, a low one included: it decides whether the sweep continues.
- Done when: every pair shown is labelled; every `contradicts` label has two page citations; the record exists at ~/code/.supervisor/plans/res/kb-sweeps/<YYYY-MM-DD>.md (new) and its label counts sum to the pairs shown; nothing in the research repo changed.
- Repo: none (reads /Users/zyoussef/code/research through a detached worktree it removes, and its papers/). Branch: none. Worktree: none of its own.
- Files owned: the record file.
- Not to touch: the research repo's checkout, branches and notes (`git worktree add --detach` and `git worktree remove` are the only git writes).
- Contracts: `kb.py pairs` output, the labels and `unchecked` in /Users/zyoussef/code/research/docs/kb-review.md "Contradiction sweep" (load `kb-write`).
- Context: /Users/zyoussef/code/research/CLAUDE.md; docs/knowledge-base.md "Claims", "Assumptions" and "Links and Related"; docs/intake.md "Reading" (tables from page images); the previous record in ~/code/.supervisor/plans/res/kb-sweeps/ for its layout.
- Environment: ~/code/.supervisor/environment.md (mac); PDFs are under /Users/zyoussef/code/research/papers/ in the main checkout, not in a worktree, in each note's folder as docs/intake.md "Storing PDFs" says (note id, or arXiv id for some older notes).
- Checks to run: `git -C /Users/zyoussef/code/research status --porcelain` prints nothing you caused; the counts sum.
- Constraints: record `origin/main`'s commit and run `python3 kb.py pairs --since <since date> --max <budget, 100>` in a detached worktree at it, ~/code/.supervisor/worktrees/research/kb-sweep-<YYYY-MM-DD> (new), never one under the checkout; don't raise `--max`; label the pair text as printed at that commit. The record: the commit, the command, its `pairs: <shown> of <found>` line, the count per label, the yield (`contradicts` per 100 pairs), the `contradicts`, `unchecked` and `different setting` pairs in full, the rest as ids with their label, and last any claim that looks wrong in its note (an audit matter, for the supervisor). Fix nothing; fetch no paper.
```

## 4. Review checklists

**Note** (stage 3), **question page** and **plan premises**: the research repo's
`docs/kb-review.md`, "Note checklist", "Question-page checklist" and "Plan checklist"; the
reviewer loads `kb-write` (`kb-use` for a plan). The experiment checklists below are this
skill's until the research repo's docs take them over.

**Abandoned plan** (after an abandon run): plan.md has `status: abandoned`; the user's reason
is under `## Method`; nothing else changed besides what `kb.py index` regenerates
(`kb.py index --check` exits 0).

**Experiment code** (stage 6a, and at 7b on the diff since the clean code review). Apply the
reviewer's ordinary code review to `src/`, `run.sh`, `requirements.txt` and any domain-repo
change, plus these, each from real failures:
- every branch the run will take is exercised before it costs real time: each stage, row and
  setting, and each failure path (out of GPU memory, a memory-guard trip, a timeout, a missing
  file) runs in the smoke or a check. A path that only the full run reaches is a finding;
- one setting failing doesn't end the run where the plan expects some not to fit: it's recorded
  and the run goes on. Long stages write each result as it completes and can resume, so a late
  crash loses at most the current item;
- gates and checks implement the plan's text exactly, no stricter and no looser (which data
  they gate, which thresholds, which mode);
- resource guards measure what can actually run out (e.g. private or committed memory, not RSS
  that counts memory-mapped files), have a test that makes them trip, and fail with a message
  saying what to change;
- the code is the method `plan.md` describes: names, shapes, dtypes, devices, seeds and the
  data actually fed; no silent fallback (to a CPU, another dtype, a default path) that would
  change results;
- platform: what runs on TheaterPC works under Windows (spawned workers, paths, quoting,
  encodings, no NCCL); no hard-coded absolute paths in committed code; the setup a fresh clone
  needs is in `run.sh` or `results.md` `## Reproduce`;
- for GPU runs, the plan's performance or profiling step measures where step time goes
  (data wait vs compute) before long runs, and the data path isn't obviously starving the GPU;
- logic used twice lives once, and code shared with another experiment or a domain repo is
  imported or pinned rather than copied where that's practical.

**Experiment** (stage 7b, together with the experiment code checklist on the diff since the
clean code review):
- the measurement tests the claim: the metric, inputs and conditions match what the claim
  says, not an easier neighbour of it;
- the criterion applied is the one fixed in the approved `plan.md` (diff `plan.md` against the
  approved commit in the task file's `## User approval (<sha>)`, before any rebase makes that
  sha unreachable; afterwards plan.md's `approved:` is the lasting record): no hypothesis,
  claim, assumption, criterion, metric, threshold or tolerance changed after approval, and
  `approved:` matches that section;
- `assumptions` in plan.md covers every assumption the tested claims use, and the setup meets
  each one as `## Method` says, or breaks it deliberately with the reason given;
- the correctness checks in `src/checks/` (`docs/experiments.md`) test the implementation's
  math, not just that it runs; they ran first in both the full and smoke modes and passed, and
  `results.md` `## Checks` reports them;
- each claim under test has a verdict (`supports | contradicts | inconclusive`) that follows
  from the criterion and the numbers; a near miss is `inconclusive` or `contradicts`, not
  `supports`. With `exploratory: true`, every verdict is `inconclusive`;
- reproducibility (`docs/experiments.md` "Reproducibility"): dependencies pinned with `==`,
  seeds fixed and recorded, the environment recorded, results from a clean tree (or marked
  exploratory), and everything that affects the results inside `src/`, `run.sh` and
  `requirements.txt`. Unless exploratory, a 7a report whose `inputs` and `results.json` ids
  equal HEAD's says the rerun reproduces, against the tolerances in the approved `plan.md`
  (restated, unchanged, in `results.md` `## Reproduce`);
- the numbers in `results.md` match `results.json`, and both match the run logs; figures come
  from the recorded run;
- the budget was kept (wall clock, downloads, GPU only under a grant, no download past 1 GB
  without the user's OK);
- domain-repo code is pinned by a merged commit sha in `results.json`;
- statuses: plan.md `status: done` (the approval commit set `approved`), and the tested notes'
  statuses follow the `verified` rule in `docs/knowledge-base.md` "Statuses", including notes
  that lose `verified` to this run's verdict;
- the paper notes' generated `Experiments` blocks are current (`kb.py index --check`).

## 5. Budgets and the GPU slot

Before a training run starts, goes on, or ends, load `experiment-runs`: its checklists cover the
start, Grafana, the marks, and closing an experiment.

- `plan.md`'s budget is three frontmatter keys: `gpu` (`yes|no`), `budget_wall_min` and
  `budget_downloads_mb` (`docs/experiments.md`). It covers the experimenter's run plus the 7a
  reproduction (wall clock, downloads, GPU), with `## Budget` giving each one's share. The
  clone's `runs/` starts empty, so count the reproduction's downloads again unless a cache
  outside the checkout (pip's) serves them. The experimenter and the 7a test-runner each
  **stop at 2× their share** and report `blocked` (reason over-budget, with what was spent and
  what's left to do). Raising the budget is the user's call.
- **Downloads past 1 GB** in total (the run's and the reproduction's together) need the user's
  OK before they start, whatever the 2× rule allows: unless the approved plan's budget already
  covers them, the experimenter stops before that download and reports `blocked` (reason
  downloads). A plan that budgets more than 1 GB says so in its report, so the user sees it at
  approval.
- GPU work follows the ledger's `## GPU slot` (one Mac GPU workload at a time). The experimenter
  asks for it as worker-rules says, and the supervisor grants it as `supervisor-state`'s
  ledger reference says. With `gpu: no` in the plan, or no grant, it stops and reports `blocked`
  instead of running.
- **Sharing the slot** (user 2026-11-24): the slot is exclusive for any step that measures speed
  (latency, throughput, timing cells). Small steps (under about 1 GB of memory) that measure
  only scores or behaviour may share it with the holder, provided the holder isn't timing at the
  time. The experimenter says which kind its step is when it asks. The supervisor records a
  sharer in the slot line (`Shared: <task>`), and both runs log in `results.md` what else was on
  the GPU while they ran.
- **TheaterPC runs** (the experimenter's and the 7a reproduction's): run the smoke on the PC
  before a long run, since the Mac smoke can't catch Windows-only failures. Wait on a run by
  polling an exit-code file the remote script writes (the log is buffered and can look empty
  while the run goes): add a `watch.py` `cmd` watch that checks that file over ssh, so the
  watch job polls it, and `await` it instead of sleeping.
- Experiments that need domain code (ZGAL in zgal, vulkan_splatting) build it as a
  separate `implementer` task on a working branch in that repo, through the normal lifecycle.
  The experiment runs against the merged commit and records its sha.

## 6. Searching the KB

Load `kb-use` and follow it: the order and the commands are `docs/kb-use.md`, "Search order"
(a question page first, then `kb.py related`, primers and area pages, `kb.py search` and
`kb.py show`, then only the line ranges you need). Run them in the main checkout for merged
knowledge, or in a worktree for a branch's. Put the claim ids and line ranges in briefs, not
the text.

When a worker's report lists `kb.py check` warnings at a primer or a question page its change
made stale, the supervisor decides whether to refresh it (a fixer, or the page's writer; the
steps are `docs/knowledge-base.md` "Primers" and `docs/kb-use.md` "Writing a question page").

## 7. Absorbing research work

On top of `change-lifecycle` step 7:
- the knowledge itself is in the KB, committed and reviewed; don't copy it into memory;
- the reader's "papers worth reading next" go to the user as a choice (stage 1), one Backlog
  `to-read` issue per report, not into a queue of reads; a research worker's
  `### Papers to pull` are queued (§2);
- friction with the workflow (unclear docs, a tool that fell short, a checklist item that missed
  something) goes into the research repo's docs, or this plugin, on a follow-up branch; bump the
  plugin's patch version for changes here.

**The contradiction sweep** (user, 2026-12-06, recurring). When a reader batch merges,
count the notes on `main` whose `read` date is on or after the date of the newest record in
`~/code/.supervisor/plans/res/kb-sweeps/` (the same notes `--since` that date takes). At **50** or more, file a sweep (the template in §3),
and run it before any replan of research work. One labeller, an `implementer` on Opus, at most
**100** pairs (the user's numbers after the first sweep, 2026-12-06), over
`kb.py pairs --since <that record's date>`; the record goes to that directory under the day's
date. How to label, and where a finding goes, is the research repo's `docs/kb-review.md`,
"Contradiction sweep". Its `contradicts` findings go to a fixer as `Related` lines, through
review like any note change. Add a line to `~/code/.supervisor/metrics.md`: the sweep's date,
pairs shown, contradictions and the yield (`contradicts` per 100 pairs). After a sweep with
the fixed pairing that finds at most 1 `contradicts` per 100 pairs, ask the user in a
`decision` issue whether to drop or change the sweep; never drop it without her answer.
