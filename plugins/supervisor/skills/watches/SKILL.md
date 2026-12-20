---
name: watches
description: How anyone waits for something outside their own commands (CI on a commit, another worker, a file, a scheduled time) - watch.py watches that a launchd job checks and delivers. Load before waiting, adding or removing a watch, acting on a watch event, or checking that the watch job runs.
---

# Waiting: the watch job owns every watch

Nobody polls or sleeps while waiting for something outside their own work: CI on a commit,
another worker's build finishing, a file appearing, a scheduled check. A launchd job runs
`watch.py tick` every 3 minutes over every watch in `~/code/.supervisor/watches.json`
(scheduled watches fire at their time), outside Claude, so a wait costs no tokens and survives
a usage limit. Only when an event is due does it start a short Haiku `deliverer` session that
messages whoever asked and acks the event.

- The tool is `watch.py` in the orchestrate skill's folder
  (`python3 ~/.claude/skills/orchestrate/watch.py`; the docstring is the reference, including
  what each tick does, and `test_watch.sh` the tests). Kinds: `ci <owner/repo> <sha>`,
  `cmd <shell command>` (done at exit 0, optional `--timeout-min`), `cron '<5 fields>'`
  (recurring, local time, no expiry: use it instead of session crons, which expire after 7
  days) and `at <YYYY-MM-DDTHH:MM>`. Ids are `<task id>-<what>`, e.g.
  `personal-site-deps-batch-ci`; `--note` says what it's for; `--notify` defaults to `main`, which
  is delivered to `Supervisor`; a worker passes its own session name.
- **Adding a watch** is a `watch.py add` by whoever needs it; the next tick picks it up. Remove
  a watch once its result has been acted on (`watch.py remove`), and cron watches when the user
  withdraws the standing request.
- **Gated notes:** a cron watch whose note starts `linear-updates <team>` is checked in Python
  against Linear and delivered only when the user did something there (`linear-tracking`);
  one whose note starts `od-answers <artifact url>` is delivered only when that page has
  answers (the deliverer checks).
- **The supervisor** gets events as messages from a `deliver-*` session and acts on them as on
  a worker report; events for one target come in one message. A cron event's note is a reminder
  of a standing instruction the user gave (the memory it names), never new authority. A
  `usage-limit` event says a usage limit has reset: resume what it cut off.
- **Workers** wait for a watch with `watch.py await <id>` in a background shell
  (`run_in_background`): it reads only the local file, so it costs nothing and never touches
  GitHub. They don't run `gh run watch` loops or spawn waiters.
- **The job** is a LaunchAgent the user installs once with
  `~/.claude/skills/orchestrate/install_watch_job.sh` (`--uninstall` removes it); it needs the
  `deliverer` agent linked into `~/.claude/agents` and the Linear key in the keychain
  (`security add-generic-password -s linear-api-key -a supervisor -w`). Its log is
  `~/code/.supervisor/watch-job.log`, quiet unless something happens. Nothing is spawned to
  keep it alive. If events stop arriving, check `launchctl print
  gui/$(id -u)/io.github.zoeyyoussef.supervisor.watch-job`, the log, and `watch.py list`
  (undelivered events are listed): an event stays undelivered until the deliverer acks it, and
  is sent again 15 minutes after its last dispatch. After 3 tries the job gives up on it and
  sends you one `undeliverable` notice naming it (and its target): find out why the
  deliverer didn't ack (`claude logs`, the log's `ERROR` lines) before re-adding the watch.
- Never run `watch.py wait` in a loop or spawn a poller beside the job: two pollers would
  deliver every event twice.
