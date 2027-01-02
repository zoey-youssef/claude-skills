---
name: experiment-runs
description: The supervisor's checklists for a training experiment from approval to clean-up - what must be true before it starts on the PC, showing it in Grafana (and how to check that the charts really have data), watching it, reading it at its marks, and closing it (results, pages, moving its data off the Mac). Load before starting, extending, checking on or ending a training run, when a new game joins training, and whenever Grafana or a progress page has to show an experiment.
---

# Running a training experiment

`research` has the stages (plan, review, approval, run, results review) and the briefs. This skill
has what the supervisor does around the run itself. How a run works on the PC is the research
repo's: `docs/experiments.md` ("TheaterPC"), `docs/pc-launcher.md`, `docs/training-data.md`.

Copy the list for the phase into the experiment's task file and tick it there, so a restart sees
what is left. A step that can't be done is written down with the reason, not skipped.

## 1. Before it starts

- [ ] The plan was reviewed independently, **then** approved by the user, for this length. Going on
      past it is a new question to them.
- [ ] It answers one question, in the cheapest version. An early check has its numbers fixed
      beforehand, and can really fire. What a free test on stored agents could answer was tried.
- [ ] The whole check set passed on the Mac **and** on the PC at the commit that will run.
- [ ] The run pauses by itself while the PC shows something full screen. It resumes after a reboot.
- [ ] Every measure that earlier experiments logged is logged, also those this one doesn't aim at.
      Time per phase is in the log.
- [ ] Before any long run, every game in it: its emulator is as fast as we can make it, or at least
      so fast that the GPU is the limit on the machine that will train (measured there, with the
      run's own network and actors; another machine or a faster network needs a new look). Its
      config is merged.
- [ ] The PC's GPU slot is claimed. Updates on the PC are paused for longer than the run takes.
- [ ] Disk: enough on the PC and the Mac for what it writes and what is copied back.

## 2. When it starts

- [ ] The watches: the chain or job ending, its alarms, and a log that stands still.
- [ ] **Grafana, in the same hour** (section 3).
- [ ] Tell the user: what runs, when the first check and the end are expected and on what measured
      speed that rests, which dashboard with which experiment name, and what the groups are called.

## 3. Grafana

The tools are on the Mac in `~/code/.supervisor/scratch/grafana/`. `export.py` turns the runs' logs
into curves and sends them every few minutes (the watch `grafana-curves`, which never fires, on
purpose). `dashboard.py` writes the dashboards. On the server a dashboard appears within about a
minute. **Two places name things, and both need the new experiment:**

1. `export.py`: a line in `SOURCES` (name, folder below `tmp/`, game). If it runs now, its name in
   `CURRENT`, and the one that is over out of it. A new game: its frames a second in `FPS`. Groups
   ("knew another game", "from nothing") go into `arm`, so that charts can compare them.
   Then `python3 export.py --dry`, and `python3 export.py`.
2. `dashboard.py`: one game at a time is "Game training", several at once "Several games at once".
   A new game goes into the `game` pick, or into `GAMES`; **a dashboard draws only the games it
   names**, and an experiment can be in its list while every chart is empty. Make the running
   experiment the default. One colour for each group. Graphs are added, never dropped. Say in the
   description what the colours mean, and which charts stay empty for this game and why.
3. `python3 dashboard.py`, then `put` the changed `.json` files into `/work/grafana/dashboards`
   over `sftp homelab-agents`.
4. Check, and only then tell the user a name:

       ~/.local/bin/uv run --no-project --with duckdb python \
         ~/.claude/skills/experiment-runs/check_grafana.py --server --queries

   It fails if a running training isn't sent, its game can't be picked, the server has older
   dashboards, or no chart has data. It lists the empty charts: each needs a reason. The watch
   `grafana-covers-training` runs the short form all the time and fires if something is missing.

Nobody here can open Grafana's pages. Say so, and ask the user to tell you if something looks odd.

## 4. While it runs

- Only the plan's checks stop a run on its results. Report at the marks, not in between: one pair
  or one agent alone misleads, so give no early numbers as findings.
- An alarm: read the job's log before anything else. Faults (a crash, weights that aren't finite,
  memory) are fixed and resumed, and told.
- The next approved chunk is queued before this one ends. A break only where a result must be read
  or the user decides.

## 5. At a mark and at the end

- [ ] The experimenter writes the results, a fresh reviewer recomputes the numbers, and only then
      does the user hear a conclusion: with the size of the gain, its range, and what a "no"
      does and doesn't rule out. Results stand beside the trivial player's.
- [ ] The choice that follows, with a recommendation and the case against it.
- [ ] Videos of typical and best play, in chat only, if the user would want to see it.
- [ ] The pages: the results report, the proposal or plan it belongs to, the board.

## 6. Closing it

- [ ] Merged, main's CI green, the branch deleted.
- [ ] Grafana: its name out of `CURRENT`, so it counts as finished.
- [ ] The GPU slot and the watches released.
- [ ] What the PC keeps (stored networks that teach or start others) is named in the task file.
- [ ] **Its data is moved off the Mac**: run folders in `tmp/` and in worktrees.

      M=~/.claude/skills/experiment-runs/move_finished.py
      python3 $M list tmp/NAME ...      # look first, also at what would stay
      python3 $M copy tmp/NAME ...      # in the background: it copies, reads back, compares
      grep -rn "tmp/NAME" <the running experiments' folders and the watches>
      python3 $M delete tmp/NAME ...    # only what was copied and hasn't changed

      It keeps the logs that Grafana's export reads, and files that something outside links to.
      It can't see paths written in scripts: that is what the `grep` is for.
- [ ] The worktree, its `.venv` and checkouts are removed, and the user hears how much space it freed.
- [ ] What went wrong is in the repo's docs, or a line here.
