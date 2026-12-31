#!/usr/bin/env python3
"""Counts this month's GitHub Actions minutes of the account's private repos, and guards pushes to them.

Public repos are free; private ones share a monthly allowance (2,000 minutes on the free plan). GitHub
bills each job rounded up to a minute, so this counts jobs the same way, times 2 on Windows and 10 on
macOS. It is our own count, not GitHub's bill: reading the bill needs a token scope we don't ask for.

  ci_minutes.py                      prints the count per repo
  ci_minutes.py --stop-at 1500       the same, exit 1 at or over that many
  ci_minutes.py --hook               as a git pre-push hook of a private repo: refuses at --stop-at, and
                                     if the count can't be made. A person can pass it by with
                                     GTH_CI_MINUTES_OK=1.
Finished runs are cached by id and attempt in ~/.cache/ci-minutes/<YYYY-MM>.json."""
import argparse
import datetime
import json
import math
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

LIMIT = 2000


def api(path):
    done = subprocess.run(["gh", "api", path], capture_output=True, text=True, timeout=60)
    if done.returncode:
        raise RuntimeError("gh api %s: %s" % (path, done.stderr.strip()[:200]))
    return json.loads(done.stdout)


def job_minutes(job):
    """What one job costs: whole minutes, started ones count; nothing if it never ran."""
    if job.get("conclusion") == "skipped" or not job.get("started_at") or not job.get("completed_at") or not job.get("runner_id"):
        return 0
    at = [datetime.datetime.fromisoformat(job[k].replace("Z", "+00:00")) for k in ("started_at", "completed_at")]
    labels = " ".join(job.get("labels") or []).lower()
    if "self-hosted" in labels:
        return 0
    times = 10 if "macos" in labels else 2 if "windows" in labels else 1
    return times * max(1, math.ceil((at[1] - at[0]).total_seconds() / 60))


def run_minutes(repo, run):
    return sum(job_minutes(j) for j in api("repos/%s/actions/runs/%s/jobs?per_page=100&filter=all" % (repo, run["id"]))["jobs"])


def month_runs(repo, since):
    """Every run since that day. GitHub answers with 1,000 at most, so more than that is an error, not a low count."""
    runs, page = [], 1
    while True:
        got = api("repos/%s/actions/runs?created=%%3E%%3D%s&per_page=100&page=%d" % (repo, since, page))["workflow_runs"]
        runs += got
        if len(got) < 100:
            return runs
        if page == 10:
            raise RuntimeError("%s has over 1,000 runs this month: the count would miss some" % repo)
        page += 1


def count(cache_file, since):
    cache = json.loads(cache_file.read_text()) if cache_file.exists() else {}
    private = [r["full_name"] for r in api("user/repos?visibility=private&affiliation=owner&sort=pushed&per_page=100") if r["pushed_at"][:10] >= since]
    total = {}
    with ThreadPoolExecutor(12) as pool:
        for repo in private:
            runs = month_runs(repo, since)
            keys = {"%s/%s/%s" % (repo, r["id"], r["run_attempt"]): r for r in runs}
            todo = [k for k in keys if k not in cache]
            found = dict(zip(todo, pool.map(lambda k: run_minutes(repo, keys[k]), todo)))
            cache.update({k: v for k, v in found.items() if keys[k]["status"] == "completed"})
            total[repo] = sum(cache.get(k, found.get(k, 0)) for k in keys)
    cache_file.parent.mkdir(parents=True, exist_ok=True)
    fresh = cache_file.with_suffix(".%d.tmp" % os.getpid())
    fresh.write_text(json.dumps(cache))
    fresh.replace(cache_file)
    return total


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--stop-at", type=int, default=1500)
    p.add_argument("--hook", action="store_true")
    a, _ = p.parse_known_args(argv)  # git passes a hook the remote's name and address
    if a.hook and os.environ.get("GTH_CI_MINUTES_OK") == "1":
        return 0
    month = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m")
    try:
        total = count(Path.home() / ".cache/ci-minutes" / (month + ".json"), month + "-01")
    except Exception as x:
        print("ci_minutes: couldn't count: %s" % x, file=sys.stderr)
        return 2
    used = sum(total.values())
    for repo, minutes in sorted(total.items(), key=lambda t: -t[1]):
        print("%-40s %5d" % (repo, minutes), file=sys.stderr if a.hook else sys.stdout)
    print("%s: about %d of %d private Actions minutes used" % (month, used, LIMIT), file=sys.stderr if a.hook else sys.stdout)
    if used >= a.stop_at:
        print("ci_minutes: at or over %d. Check locally and push after the 1st (UTC), or ask the user." % a.stop_at, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
