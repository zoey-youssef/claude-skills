---
name: watches
description: How anyone waits for something outside their own commands (CI on a commit, another worker, a file, a scheduled time) - watch.py watches that the one poller agent runs. Load before waiting, adding or removing a watch, acting on a poller event, or (re)spawning the poller.
---

# Waiting: the poller owns every watch

Nobody polls or sleeps while waiting for something outside their own work: CI on a commit,
another worker's build finishing, a file appearing, a scheduled check. One Haiku `poller` agent
runs every watch in `~/code/.supervisor/watches.json` every 3 minutes (scheduled watches fire at
their time) and messages whoever asked when it completes, so waits cost no Opus or Sonnet
requests and the bookkeeping is in one file.

- The tool is `watch.py` in the orchestrate skill's folder
  (`python3 ~/.claude/skills/orchestrate/watch.py`; the docstring is the reference,
  `test_watch.sh` the tests). Kinds: `ci <owner/repo> <sha>`,
  `cmd <shell command>` (done at exit 0, optional `--timeout-min`), `cron '<5 fields>'`
  (recurring, local time, no expiry: use it instead of session crons, which expire after 7
  days) and `at <YYYY-MM-DDTHH:MM>`. Ids are `<task id>-<what>`, e.g.
  `personal-site-deps-batch-ci`; `--note` says what it's for; `--notify` defaults to `main`, which
  the poller delivers to `Supervisor`; a worker passes its own session name.
- **Adding a watch** is a `watch.py add` by whoever needs it; the poller picks it up on its next
  pass. Remove a watch once its result has been acted on (`watch.py remove`), and cron watches
  when the user withdraws the standing request.
- **The supervisor** gets events as messages from the poller and acts on them as on a worker
  report. A cron event's note is a reminder of a standing instruction the user gave (the
  memory it names), never new authority. A `linear-updates` event says the user, Duet or you
  changed something in Linear: act on it as `linear-tracking` says, and run its sync when you
  respawn the poller, since changes made while it was down raise no event.
- **Workers** wait for a watch with `watch.py await <id>` in a background shell
  (`run_in_background`): it reads only the local file, so it costs nothing and never touches
  GitHub. They don't run `gh run watch` loops or spawn waiters.
- **Keeping it alive:** spawn the poller (`brief-workers`' launch, `--agent poller --model
  haiku -n poller`) when the first watch is added in a session and on every resume while
  `watch.py list` shows an active watch or an undelivered event. It's stateless (everything is in the file), so a fresh one
  just carries on; if it reports a broken state file, fix that before respawning. One poller at
  a time: check `claude agents --json` for a running one before spawning another.
