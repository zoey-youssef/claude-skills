#!/usr/bin/env python3
"""Does Grafana show every training that is running now? Exits 1 and says what's missing if not.

check_grafana.py [--server] [--queries]
  (nothing)   each run that wrote its log in the last 30 minutes belongs to an experiment in export.py's SOURCES,
              was sent in the last 30 minutes, and its game is one that a dashboard lets you pick
  --server    the dashboards on the server are the ones here (over sftp)
  --queries   every chart's query gives data for that experiment (needs duckdb: uv run --no-project --with duckdb
              python check_grafana.py --queries). Lists the charts that stay empty: each needs a reason

Reads $SUPERVISOR_DIR (~/code/.supervisor): tmp/**/trained/runs/<run>/feed.jsonl, and scratch/grafana/{export.py,
out/, *.json}. Folders named trial, smoke or speed don't count."""
import glob, importlib.util, json, os, re, subprocess, sys, tempfile, time

S = os.path.expanduser(os.environ.get("SUPERVISOR_DIR", "~/code/.supervisor"))
G, MINUTES = S + "/scratch/grafana", 30
DASHBOARDS = "/work/grafana/dashboards"


def sources():
    spec = importlib.util.spec_from_file_location("grafana_export", G + "/export.py")
    module = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    spec.loader.exec_module(module)
    return {folder: experiment for experiment, folder, _ in module.SOURCES}


def live():
    """(folder below tmp/, run) of each log written lately"""
    for feed in glob.glob(S + "/tmp/*/**/trained/runs/*/feed.jsonl", recursive=True):
        folder, run = os.path.relpath(feed, S + "/tmp").split("/trained/runs/")
        if time.time() - os.path.getmtime(feed) < MINUTES * 60 and not {"trial", "smoke", "speed"} & set(folder.split("/")):
            yield folder, run.split("/")[0]


def born(folder, run):
    return json.loads(open(f"{S}/tmp/{folder}/trained/runs/{run}/feed.jsonl").readline() or "{}").get("t", time.time())


def unsent(folder, run, sent):
    """Seconds that the oldest row written after `sent` has waited: a run can go on after hours in which others trained"""
    for line in open(f"{S}/tmp/{folder}/trained/runs/{run}/feed.jsonl"):
        t = json.loads(line).get("t", 0) if line.endswith("}\n") else 0
        if t > sent:
            return time.time() - t
    return 0


def dashboards():
    return {os.path.basename(p): json.load(open(p)) for p in sorted(glob.glob(G + "/*.json"))}


def games_to_pick(dashboard):
    return {o["value"] for v in dashboard["templating"]["list"] if v["name"] == "game" for o in v.get("options", [])}


def compare_with_server(wrong):
    with tempfile.TemporaryDirectory() as there:
        names = list(dashboards())
        subprocess.run(["sftp", "-q", "-o", "BatchMode=yes", "-b", "-", "homelab-agents"], text=True, stdout=subprocess.DEVNULL,
                       input="".join(f'-get {DASHBOARDS}/{n} "{there}/{n}"\n' for n in names), check=True, timeout=60)
        for n in names:
            p = os.path.join(there, n)
            if not os.path.exists(p) or open(p, "rb").read() != open(f"{G}/{n}", "rb").read():
                wrong.append(f"{n} on the server isn't the one here: put it in {DASHBOARDS}")


def try_queries(experiment, game, wrong):
    import duckdb
    base = f"{G}/out/{experiment}"
    runs = sorted(os.path.basename(os.path.dirname(p)) for p in glob.glob(base + "/*/curve.jsonl"))
    con, ids = duckdb.connect(), ",".join(f"'{experiment}/{r}'" for r in runs)
    con.sql("CREATE TABLE iterations AS " + " UNION ALL BY NAME ".join(
        f"SELECT *, '{experiment}/{r}' AS run_id FROM read_json('{base}/{r}/curve.jsonl', format='newline_delimited', sample_size=-1)" for r in runs))
    con.sql("CREATE TABLE runs AS " + " UNION ALL ".join(
        f"SELECT '{experiment}/{r}' AS run_id, '{json.load(open(f'{base}/{r}/about.json')).get('arm', '')}' AS arm, '' AS finished" for r in runs))
    good, empty = 0, []
    for name, d in dashboards().items():
        if game not in games_to_pick(d):
            continue
        for panel in d["panels"]:
            for target in panel.get("targets", []):
                if "global_step" not in target["rawSql"] or panel["type"] == "table":
                    continue
                sql = target["rawSql"].replace("${game:sqlstring}", f"'{game}'").replace("${run:sqlstring}", ids).replace("$every", "500000")
                try:
                    shown = any(row[2] is not None for row in con.sql(sql).fetchall())
                except duckdb.BinderException:  # a column that this training doesn't log
                    shown = False
                except duckdb.Error as error:
                    wrong.append(f"{name}, {panel['title']}: {str(error).splitlines()[0]}")
                    continue
                good += shown
                if not shown:
                    empty.append(panel["title"])
    print(f"{experiment}: {good} charts have data; empty: {', '.join(empty) or 'none'}")
    if not good:
        wrong.append(f"{experiment}: no chart shows anything")


def main(options):
    wrong, seen, known = [], {}, sources()
    pickable = set().union(*(games_to_pick(d) for d in dashboards().values()))
    for folder, run in live():
        experiment = known.get(folder)
        if not experiment:
            wrong.append(f"tmp/{folder} trains, but isn't in export.py's SOURCES")
            continue
        curve = f"{G}/out/{experiment}/{run}/curve.jsonl"
        sent = os.path.join(os.path.dirname(curve), ".curve.jsonl.sent")
        if not os.path.exists(sent) and time.time() - born(folder, run) < 1500:
            continue  # its first row reaches the Mac with the chain's next copy, and the next round after that sends it
        if not os.path.exists(sent) or unsent(folder, run, os.path.getmtime(sent)) > MINUTES * 60:
            wrong.append(f"{experiment}/{run} trains, but nothing was sent for {MINUTES} minutes: log.txt, and the watch grafana-curves")
            continue
        games = {json.loads(line)["game"] for line in open(curve)}
        seen.setdefault(experiment, set()).update(games)
        for game in sorted(games - pickable):
            wrong.append(f"{experiment} is {game}, which no dashboard lets you pick: dashboard.py")
    if "--server" in options:
        compare_with_server(wrong)
    if "--queries" in options:
        for experiment, games in sorted(seen.items()):
            for game in sorted(games & pickable):
                try_queries(experiment, game, wrong)
    for line in dict.fromkeys(wrong):
        print("WRONG:", line)
    if not wrong:
        print("fine:", ", ".join(f"{e} ({', '.join(sorted(g))})" for e, g in sorted(seen.items())) or "nothing trains")
    return bool(wrong)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
