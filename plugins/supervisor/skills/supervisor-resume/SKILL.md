---
name: supervisor-resume
description: How the supervisor resumes after a restart or interruption - reconcile every ledger row with git, CI and the task file, then carry on or respawn its worker, the poller and pending questions. Load at the start of a supervisor session in ~/code that has a ledger (the SessionStart hook says resume).
---

# Resume the supervisor

**Resuming** (a SessionStart hook prints the ledger in `~/code`; otherwise read it first):
0. Name this session `Supervisor` if it isn't (`/rename Supervisor`; `brief-workers`).
1. Reconcile each row with reality in **both directions**, after `git -C <repo> fetch`
   (rows at `testing` or `awaiting-user` have no branch: check only their task file's report or
   result):
   - at `merging` or later, the merged check below comes first; once it passes, a missing
     branch and worktree are expected;
   - `git -C <worktree> status` (including a rebase in progress) and `git log`;
   - whether the local branch, `origin/<branch>` and the ledger's commit are the same sha. If
     the branch moved after review or CI (`pushed`, `ci`, `awaiting-merge` or later), the stage
     goes back to `review N+1`, for the new commit. At `addressing N` or `fixing` a moving
     branch is expected: go to `review N+1` only if the worktree is clean and the task file has
     `## Report (implementer|fixer, <first 7 chars of HEAD>` with status ready-for-review or
     fixed (not blocked or escalated), unless it's a fixer report marked `wording-only`, which
     skips the review (`change-lifecycle` step 3); otherwise resume that worker (step 2);
   - CI for that exact commit (`gh run list --commit <sha>`);
   - at `review N`: whether the task file already has the review of the ledger's commit
     (`grep -n '^## Review N (<first 7 chars of the sha>' <task file>`). If it does, the
     reviewer finished: move to `addressing N` (or on, if it said clean) instead of reviewing
     again. Likewise `## Report (test-runner, <sha>)` for the ledger's commit at `ci` or `testing`;
   - only at `merging` or later: whether it's merged
     (`git -C <repo> merge-base --is-ancestor <commit> origin/<default>`). Before that stage the
     check means nothing, since a branch with no commits yet is trivially an ancestor.

   Where reality is ahead, move the row forward. Where it's behind (e.g. `pushed` but the branch
   isn't on the remote), move it back and redo that step.
   Then sync Linear (`linear-tracking`, "Sync, and when Linear is down"; if it's down, go on
   from the local files as that says). Give a live row without an issue one. Git and the ledger
   win on how far a task got: save the status it should have. The user's own changes (a cancel,
   a move to Todo, a comment) win on whether it goes on. An In Progress `Supervisor` issue
   without a row, unless it's a parent with open sub-issues, is either finished (set it to Done)
   or lost (give it a row from its task file).
2. Check `claude agents --json --all` for each row's session. One still running carries on: tell it
   the supervisor restarted only if it's waiting on you. Respawn the rest fresh:
   - implementers and fixers get their task file, the worktree and "resume from your
     checkpoints", plus whatever their stage calls for: "address review N findings in <task
     file>" for `addressing N`, the test-runner report pointer for `fixing`, the push
     instruction for an approved review;
   - reviewers and test-runners whose session isn't running get fresh ones, unless their section
     is already in the task file (step 1).
3. Respawn the poller if it isn't running and `watch.py list` shows active watches or undelivered
   events (`watches`).
4. Re-ask the user any pending decision (open `decision` and `waiting-on-zoey` issues without an
   answer, and what's still open on the legacy Open Decisions page), and give them again the
   checklist of each `awaiting-user` row without a recorded result. Briefly tell them what was
   resumed.
