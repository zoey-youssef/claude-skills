#!/usr/bin/env python3
"""Moves a finished experiment's folders from this Mac to the home server: copy, compare, then delete here.

move_finished.py list|copy|delete <folder> ...     folders below $SUPERVISOR_DIR (~/code/.supervisor), e.g. tmp/three-games
  list     sizes, and what would stay here
  copy     one tar and one list of checksums a folder, to /training/experiment-runs on the server. Each is read back
           and compared. A folder that is there already is skipped
  delete   only folders that were copied, file by file, and only files that still are what was copied

Stays here: .venv, checkouts, build output (never copied); feed.jsonl and status.json (Grafana's export reads them);
what a link from outside the given folders points at. Before `delete`, check that nothing running reads the folders.
Lists and results: $SUPERVISOR_DIR/moved/. To get one back: sftp homelab-agents, get its .tar, untar in an empty folder."""
import hashlib, os, subprocess, sys, tarfile

S = os.path.realpath(os.path.expanduser(os.environ.get("SUPERVISOR_DIR", "~/code/.supervisor")))
THERE, HERE = "/training/experiment-runs", S + "/moved"
SKIP = {".venv", "__pycache__", "checkout", "chain-code", "target", ".git", "node_modules"}
STAYS = {"feed.jsonl", "status.json"}


def files(root):
    for d, subs, names in os.walk(root):
        links = [x for x in subs if os.path.islink(os.path.join(d, x))]
        subs[:] = [x for x in subs if x not in SKIP and x not in links]
        for x in sorted(names + [x for x in links if x not in SKIP]):
            yield os.path.join(d, x)


def sha(f):
    h = hashlib.sha256()
    for block in iter(lambda: f.read(1 << 20), b""):
        h.update(block)
    return h.hexdigest()


def file_sha(path):
    with open(path, "rb") as f:
        return sha(f)


def sftp(commands):
    subprocess.run(["sftp", "-q", "-o", "BatchMode=yes", "-b", "-", "homelab-agents"], input=commands, text=True, check=True,
                   stdout=subprocess.DEVNULL, cwd=HERE)


def name_of(folder):
    return folder.strip("/").replace("/", "-")


def copied():
    try:
        with open(HERE + "/result.txt") as f:
            return {line.split()[1] for line in f if line.startswith("OK ")}
    except FileNotFoundError:
        return set()


def linked_from_outside(roots):
    """Targets below the roots of links that aren't themselves below them"""
    inside = lambda p: any(p == r or p.startswith(r + "/") for r in roots)
    found = set()
    for top in ("tmp", "worktrees", "scratch"):
        for d, subs, names in os.walk(f"{S}/{top}"):
            subs[:] = [x for x in subs if x not in {".venv", ".git", "node_modules", "target"}]
            for x in subs + names:
                p = os.path.join(d, x)
                if os.path.islink(p) and not inside(p):
                    for target in (os.path.normpath(os.path.join(d, os.readlink(p))), os.path.realpath(p)):
                        if inside(target):
                            found.add(target)
    return found


def stays(path, kept):
    return os.path.basename(path) in STAYS or any(path == k or path.startswith(k + "/") for k in kept)


def copy(folder):
    n, root = name_of(folder), f"{S}/{folder}"
    if n in copied():
        return print("there already:", n)
    want, all_files = {}, list(files(root))
    space = os.statvfs(S)
    if space.f_bavail * space.f_frsize < sum(os.lstat(p).st_size for p in all_files) * 2 + 1.7e9:
        sys.exit(f"too little space here for {n}: its tar and the copy read back")
    tar = f"{HERE}/{n}.tar"
    with tarfile.open(tar, "w") as t:
        for p in all_files:
            inside = os.path.relpath(p, root)
            want[inside] = "link " + os.readlink(p) if os.path.islink(p) else file_sha(p)
            t.add(p, f"{n}/{inside}", recursive=False)
    with tarfile.open(tar) as t:
        # the same file twice (a hard link) is a link in the tar, and extractfile follows it
        got = {m.name[len(n) + 1:]: "link " + m.linkname if m.issym() else sha(t.extractfile(m)) for m in t}
    if got != want:
        sys.exit(f"the tar of {n} isn't what is in the folder: does something still write there?")
    with open(f"{HERE}/{n}.sha256", "w") as f:
        f.writelines(f"{h}  {n}/{a}\n" for a, h in sorted(want.items()))
    sftp(f'-mkdir {THERE}\nput "{n}.tar" "{THERE}/{n}.tar"\nput "{n}.sha256" "{THERE}/{n}.sha256"\n')
    whole = file_sha(tar)
    size = os.path.getsize(tar)
    os.remove(tar)
    for name, right in ((n + ".tar", whole), (n + ".sha256", file_sha(f"{HERE}/{n}.sha256"))):
        sftp(f'get "{THERE}/{name}" back\n')
        back = file_sha(HERE + "/back")
        os.remove(HERE + "/back")
        if back != right:
            sys.exit(f"the server's {name} isn't the same")
    with open(HERE + "/result.txt", "a") as f:
        f.write(f"OK {n} {len(want)} files {size} bytes {whole}\n")
    print(f"copied and compared: {n}, {len(want)} files, {size / 1e6:.0f} MB")


def delete(folder, kept):
    n, freed, left = name_of(folder), 0, 0
    if n not in copied():
        sys.exit(f"{n} isn't copied yet")
    with open(f"{HERE}/{n}.sha256") as f:
        lines = f.read().splitlines()
    for line in lines:
        was, inside = line.split("  ", 1)
        p = f"{S}/{folder}/{inside[len(n) + 1:]}"
        if was.startswith("link ") or os.path.islink(p) or not os.path.isfile(p):
            continue
        if stays(p, kept):
            left += 1
        elif file_sha(p) != was:
            left += 1
            print("changed since, kept:", p)
        else:
            freed += os.lstat(p).st_blocks * 512
            os.remove(p)
    print(f"{n}: freed {freed / 1e6:.0f} MB, {left} files stay")


def main(what, folders):
    folders = [os.path.relpath(os.path.join(S, f), S) for f in folders]
    for f in folders:
        if f.startswith("..") or f.count("/") < 1 or not os.path.isdir(f"{S}/{f}") or os.path.islink(f"{S}/{f}"):
            sys.exit(f"not a folder at least two levels below {S}: {f}")
    os.makedirs(HERE, exist_ok=True)
    kept = linked_from_outside([f"{S}/{f}" for f in folders]) if what != "copy" else ()
    for f in folders:
        if what == "list":
            all_files = list(files(f"{S}/{f}"))
            size = lambda some: sum(os.lstat(p).st_blocks * 512 for p in some) / 1e6
            print(f"{f:40} {size(all_files):8.0f} MB {len(all_files):6} files, {size([p for p in all_files if stays(p, kept)]):6.0f} MB stays"
                  + (", copied" if name_of(f) in copied() else ""))
        elif what == "copy":
            copy(f)
        else:
            delete(f, kept)


if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[1] not in ("list", "copy", "delete"):
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2:])
