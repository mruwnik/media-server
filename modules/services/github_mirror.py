"""Mirror GitHub repos into bare repos plus an append-only trail of bundles.

The bare mirror is the only mutable thing per repo and lives outside the
Filen-synced tree. Each run that sees new refs adds a <stamp>.refs listing and,
when there are new objects, a <stamp>.bundle holding just those, so the backup
only ever gains files. Restore: clone the first bundle, fetch the rest in order.
"""
import argparse
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

REFSPECS = ["+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"]


def git(*args, stdin=None, env=None):
    return subprocess.run(
        ["git", *map(str, args)], input=stdin, env=env, capture_output=True, text=True, check=True
    ).stdout


def ensure_mirror(path, url):
    if path.exists():
        return
    tmp = path.with_name(path.name + ".new")
    git("init", "-q", "--bare", tmp)
    git("-C", tmp, "config", "remote.origin.url", url)
    for spec in REFSPECS:
        git("-C", tmp, "config", "--add", "remote.origin.fetch", spec)
    # A force-push upstream orphans the old commits; they must outlive gc, both
    # as history and as prerequisites of the next bundle.
    git("-C", tmp, "config", "gc.pruneExpire", "never")
    tmp.rename(path)


def publish(staged, dest):
    # link() refuses to overwrite, and the rename-like move keeps Filen from
    # uploading a half-written file.
    os.link(staged, dest)
    staged.unlink()


def snapshot(mirror, out, stage, stamp):
    listings = sorted(out.glob("*.refs"))
    current = git("-C", mirror, "for-each-ref", "--format=%(objectname) %(refname)")
    if listings and listings[-1].read_text() == current:
        return
    known = {line.split()[0] for f in listings for line in f.read_text().splitlines()}
    exclude = "".join(f"^{sha}\n" for sha in sorted(known))
    out.mkdir(parents=True, exist_ok=True)
    staged = stage / f"{out.name}.{stamp}"
    if git("-C", mirror, "rev-list", "--objects", "--all", "--stdin", stdin=exclude):
        git("-C", mirror, "bundle", "create", "-q", f"{staged}.bundle", "--all", "--stdin", stdin=exclude)
        publish(Path(f"{staged}.bundle"), out / f"{stamp}.bundle")
    Path(f"{staged}.refs").write_text(current)
    publish(Path(f"{staged}.refs"), out / f"{stamp}.refs")


def mirror_one(url, mirror, out, stage, stamp, env=None):
    ensure_mirror(mirror, url)
    # A repo can move between public and private; follow the configured URL.
    git("-C", mirror, "config", "remote.origin.url", url)
    git("-C", mirror, "fetch", "-q", "--no-prune", "origin", env=env)
    snapshot(mirror, out, stage, stamp)


def ssh_env(key, known_hosts):
    return os.environ | {
        "GIT_SSH_COMMAND": f"ssh -i {key} -o IdentitiesOnly=yes -o UserKnownHostsFile={known_hosts} -o StrictHostKeyChecking=yes -o BatchMode=yes",
    }


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--user", required=True)
    p.add_argument("--mirrors", type=Path, required=True)
    p.add_argument("--bundles", type=Path, required=True)
    p.add_argument("--keys", type=Path, required=True, help="holds <repo>_ed25519 deploy keys")
    p.add_argument("--known-hosts", type=Path, required=True)
    p.add_argument("--private", action="append", default=[], help="repo fetched over ssh with its deploy key")
    p.add_argument("repos", nargs="*")
    args = p.parse_args()

    # Inside the bundles tree: link() can't cross the separate ReadWritePaths
    # mounts. filen_backup.js skips it.
    stage = args.bundles / ".staging"
    stage.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H%M%SZ")
    sources = [(n, f"https://github.com/{args.user}/{n}.git", None) for n in args.repos] + [
        (n, f"git@github.com:{args.user}/{n}.git", ssh_env(args.keys / f"{n}_ed25519", args.known_hosts))
        for n in args.private
    ]
    failed = []
    for name, url, env in sources:
        try:
            mirror_one(url, args.mirrors / f"{name}.git", args.bundles / name, stage, stamp, env)
        except subprocess.CalledProcessError as e:
            failed.append(name)
            print(f"{name}: {e.stderr.strip()}", file=sys.stderr)
        except OSError as e:
            failed.append(name)
            print(f"{name}: {e}", file=sys.stderr)
    if failed:
        sys.exit(f"failed: {' '.join(failed)}")


if __name__ == "__main__":
    main()
