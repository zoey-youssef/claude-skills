#!/usr/bin/env python3
"""Archive closed ZOE issues, so the Linear free plan's active-issue limit isn't reached.

Archives only issues in a completed or canceled state that were closed at least
--older-than-days ago (default 7). Open issues are never touched. Archiving can be undone, and
archived issues stay searchable. The archived ids are appended to
~/code/.supervisor/linear-archived.txt. It uses the keychain key (watch.py's linear_key), which
is never printed. Zoey OK'd this weekly on 2026-12-20.

Usage: linear_archive_closed.py [--older-than-days N] [--dry]
"""
import argparse
import datetime as dt
import json
import os
import sys
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import watch  # noqa: E402

URL = os.environ.get("WATCH_LINEAR_URL", "https://api.linear.app/graphql")
QUERY = """query($after:String){ issues(first:100, after:$after, filter:{team:{key:{eq:"ZOE"}},
  state:{type:{in:["completed","canceled"]}}}){ nodes{ id identifier completedAt canceledAt
  state{type} } pageInfo{hasNextPage endCursor} } }"""
ARCHIVE = "mutation($id:String!){ issueArchive(id:$id){ success } }"


def gql(key, query, variables):
    req = urllib.request.Request(URL, data=json.dumps({"query": query, "variables": variables}).encode(),
                                 headers={"Authorization": key, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        reply = json.load(r)
    if reply.get("errors"):
        raise RuntimeError("; ".join(e.get("message", "?") for e in reply["errors"])[:300])
    return reply["data"]


def closed_before(key, cutoff):
    out, after = [], None
    while True:
        page = gql(key, QUERY, {"after": after})["issues"]
        for n in page["nodes"]:
            if n["state"]["type"] not in ("completed", "canceled"):
                continue  # the filter should never return one; never archive an open issue
            closed = n.get("completedAt") or n.get("canceledAt")
            if closed and dt.datetime.fromisoformat(closed.replace("Z", "+00:00")) <= cutoff:
                out.append((n["id"], n["identifier"]))
        if not page["pageInfo"]["hasNextPage"]:
            return out
        after = page["pageInfo"]["endCursor"]


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--older-than-days", type=float, default=7)
    p.add_argument("--dry", action="store_true")
    a = p.parse_args()
    key = watch.linear_key()
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=a.older_than_days)
    issues = closed_before(key, cutoff)
    if a.dry:
        print(f"{len(issues)} closed before {cutoff:%Y-%m-%d %H:%M}Z (dry run): "
              + " ".join(i for _, i in issues))
        return 0
    done, failed = [], []
    for uid, ident in issues:
        try:
            ok = gql(key, ARCHIVE, {"id": uid})["issueArchive"]["success"]
        except (RuntimeError, OSError, ValueError) as err:
            ok = False
            ident = f"{ident} ({err})"
        (done if ok else failed).append(ident)
    if done:
        with open(os.path.expanduser("~/code/.supervisor/linear-archived.txt"), "a") as f:
            f.write(f"# {dt.date.today()}\n" + "\n".join(done) + "\n")
    print(f"archived {len(done)}; failed {len(failed)}" + (": " + " ".join(failed)[:500] if failed else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
