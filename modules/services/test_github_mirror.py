import os
import subprocess
import time

import pytest

from github_mirror import mirror_one


@pytest.fixture(autouse=True)
def git_env(monkeypatch):
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", "/dev/null")
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    for k in ("AUTHOR", "COMMITTER"):
        monkeypatch.setenv(f"GIT_{k}_NAME", "t")
        monkeypatch.setenv(f"GIT_{k}_EMAIL", "t@t")


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout.strip()


@pytest.fixture
def upstream(tmp_path):
    work = tmp_path / "work"
    git("init", "-q", "-b", "master", str(work))
    remote = tmp_path / "upstream.git"
    git("init", "-q", "--bare", str(remote))
    git("-C", str(work), "remote", "add", "origin", str(remote))
    return work


def commit(work, msg):
    (work / "f").write_text(msg)
    git("-C", str(work), "add", "f")
    git("-C", str(work), "commit", "-qm", msg)
    return git("-C", str(work), "rev-parse", "HEAD")


def push(work, *refs):
    git("-C", str(work), "push", "-qf", "origin", *refs)


@pytest.fixture
def run(tmp_path, upstream):
    url = str(tmp_path / "upstream.git")
    mirror, out, stage = tmp_path / "m.git", tmp_path / "out", tmp_path / "stage"
    stage.mkdir()
    stamps = iter(f"2026-01-{d:02d}T000000Z" for d in range(1, 30))
    return lambda: mirror_one(url, mirror, out, stage, next(stamps))


def restore(out, dest):
    bundles = sorted(out.glob("*.bundle"))
    git("clone", "-q", "--mirror", str(bundles[0]), str(dest))
    for b in bundles[1:]:
        git("-C", str(dest), "fetch", "-q", str(b), "+refs/*:refs/*")
    return dest


def age_objects(repo):
    # gc only prunes unreachable objects older than gc.pruneExpire (2 weeks by default)
    year_ago = time.time() - 365 * 86400
    for f in (repo / "objects").rglob("*"):
        os.utime(f, (year_ago, year_ago))


def has(repo, sha):
    return subprocess.run(["git", "-C", str(repo), "cat-file", "-e", f"{sha}^{{commit}}"]).returncode == 0


def test_force_push_keeps_history_in_mirror_and_bundles(tmp_path, upstream, run):
    old = commit(upstream, "a")
    push(upstream, "master")
    run()
    git("-C", str(upstream), "checkout", "-q", "--orphan", "rewritten")
    new = commit(upstream, "b")
    push(upstream, "rewritten:master")
    run()
    git("-C", str(tmp_path / "upstream.git"), "gc", "-q", "--prune=now")
    age_objects(tmp_path / "m.git")
    git("-C", str(tmp_path / "m.git"), "gc", "-q")

    restored = restore(tmp_path / "out", tmp_path / "restored.git")
    assert has(tmp_path / "m.git", old)
    assert has(restored, old)
    assert git("-C", str(restored), "rev-parse", "refs/heads/master") == new


def test_deleted_upstream_branch_survives(tmp_path, upstream, run):
    commit(upstream, "a")
    push(upstream, "master", "master:doomed")
    run()
    git("-C", str(tmp_path / "upstream.git"), "branch", "-D", "doomed")
    run()

    assert git("-C", str(tmp_path / "m.git"), "branch", "--list", "doomed") != ""


def test_unchanged_run_writes_nothing(tmp_path, upstream, run):
    commit(upstream, "a")
    push(upstream, "master")
    run()
    before = sorted(p.name for p in (tmp_path / "out").iterdir())
    run()

    assert sorted(p.name for p in (tmp_path / "out").iterdir()) == before


def test_ref_only_change_writes_listing_without_bundle(tmp_path, upstream, run):
    sha = commit(upstream, "a")
    push(upstream, "master")
    run()
    push(upstream, "master:alias")
    run()

    out = tmp_path / "out"
    assert len(list(out.glob("*.bundle"))) == 1
    assert f"{sha} refs/heads/alias" in sorted(out.glob("*.refs"))[-1].read_text()


def test_new_commits_go_in_a_new_bundle(tmp_path, upstream, run):
    commit(upstream, "a")
    push(upstream, "master")
    run()
    sha = commit(upstream, "b")
    push(upstream, "master")
    run()

    out = tmp_path / "out"
    assert len(list(out.glob("*.bundle"))) == 2
    assert has(restore(out, tmp_path / "restored.git"), sha)
