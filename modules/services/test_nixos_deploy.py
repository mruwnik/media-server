"""nixos_deploy.sh against a real signed git history, with nix and mail stubbed."""
import os
import subprocess
import time
from pathlib import Path

import pytest

SCRIPT = Path(__file__).with_name("nixos_deploy.sh")

STUBS = {
    # The dry-run plan goes to stderr, like nix's.
    "nix": 'echo "nix $*" >>"$STUB/calls"; cat "$STUB/plan" >&2',
    "nixos-rebuild": 'echo "nixos-rebuild $*" >>"$STUB/calls"; exit "$(cat "$STUB/rebuild-rc")"',
    "msmtp": '{ cat; echo "--END--"; } >>"$STUB/mail"',
    "runuser": 'echo "runuser $*" >>"$STUB/calls"; shift 3; exec "$@"',
    "yq": "echo owner@example.com",
    "analyze-flake-update": f'exec python3 {SCRIPT.with_name("analyze_flake_update.py")} "$@"',
}


def git(cwd, *args):
    return subprocess.run(
        ["git", *args], cwd=cwd, check=True, capture_output=True, text=True
    ).stdout.strip()


class Box:
    def __init__(self, tmp):
        self.tmp = tmp
        self.stub = tmp / "stub"
        self.origin = tmp / "origin"
        self.checkout = tmp / "nixos"
        self.key = tmp / "key"
        self.state = tmp / "state"
        for d in (self.stub, self.origin, self.state, tmp / "bin", tmp / "home"):
            d.mkdir()
        for name, body in STUBS.items():
            path = tmp / "bin" / name
            path.write_text(f"#!/bin/sh\n{body}\n")
            path.chmod(0o755)
        (self.stub / "rebuild-rc").write_text("0")
        (self.stub / "plan").write_text("")
        (tmp / "config").write_text("notify_email: owner@example.com\n")
        subprocess.run(
            ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(self.key)],
            check=True,
        )
        pub = self.key.with_suffix(".pub").read_text().split()
        (tmp / "signers").write_text(f"deploy@test {pub[0]} {pub[1]}\n")
        git(self.origin, "init", "-q", "-b", "master")
        self.push("first")
        git(tmp, "clone", "-q", str(self.origin), str(self.checkout))

    def push(self, message, signed=True):
        sign = ["-c", "gpg.format=ssh", "-c", f"user.signingkey={self.key}.pub"]
        git(
            self.origin, "-c", "user.name=t", "-c", "user.email=t@test", *sign,
            "commit", "-q", "--allow-empty", "-m", message, "-S" if signed else "--no-gpg-sign",
        )
        return git(self.origin, "rev-parse", "HEAD")

    def run(self):
        env = {
            "PATH": f"{self.tmp / 'bin'}:{os.environ['PATH']}",
            "HOME": str(self.tmp / "home"),
            "STUB": str(self.stub),
            "NIXOS_DIR": str(self.checkout),
            "OWNER": "dan",
            "ORIGIN_URL": str(self.origin),
            "ALLOWED_SIGNERS": str(self.tmp / "signers"),
            "SSH_KEYGEN": "ssh-keygen",
            "NOTIFY_CONFIG": str(self.tmp / "config"),
            "STATE_DIRECTORY": str(self.state),
        }
        return subprocess.run(
            ["bash", str(SCRIPT)], env=env, capture_output=True, text=True
        )

    def head(self):
        return git(self.checkout, "rev-parse", "HEAD")

    def calls(self, command):
        path = self.stub / "calls"
        lines = path.read_text().splitlines() if path.exists() else []
        return [line for line in lines if line.startswith(command)]

    def mails(self):
        path = self.stub / "mail"
        return path.read_text().split("--END--\n")[:-1] if path.exists() else []


@pytest.fixture
def box(tmp_path):
    return Box(tmp_path)


def test_nothing_to_do_when_checkout_matches_origin(box):
    assert box.run().returncode == 0
    assert box.calls("nixos-rebuild") == []
    assert box.mails() == []


def test_switches_to_the_verified_commit_then_advances_the_checkout(box):
    new = box.push("second")
    assert box.run().returncode == 0
    assert box.calls("nixos-rebuild") == [
        f"nixos-rebuild switch --flake git+file://{box.checkout}?rev={new}#ahiru"
    ]
    assert box.head() == new
    # Root writing into the owner's .git leaves objects the owner can't replace.
    assert "runuser -u dan -- git fetch --no-tags origin" in box.calls("runuser")
    assert ["successfully" in m for m in box.mails()] == [True]


def test_failed_build_leaves_checkout_behind_and_is_retried_quietly(box):
    old = box.head()
    box.push("second")
    (box.stub / "rebuild-rc").write_text("1")
    box.run()
    box.run()
    assert box.head() == old
    assert len(box.calls("nixos-rebuild")) == 2
    assert ["FAILED" in m for m in box.mails()] == [True]


def age_the_failure(box):
    rev, mailed = (box.state / "failed").read_text().split()
    (box.state / "failed").write_text(f"{rev} {int(mailed) - 21 * 3600}\n")


@pytest.mark.parametrize(
    "change", [lambda box: box.push("third"), age_the_failure], ids=["new commit", "a day later"]
)
def test_persistent_failure_mails_again_on_a_new_commit_or_after_a_day(box, change):
    box.push("second")
    (box.stub / "rebuild-rc").write_text("1")
    box.run()
    change(box)
    box.run()
    assert len(box.mails()) == 2


def test_success_after_failures_deploys_and_forgets_them(box):
    new = box.push("second")
    (box.stub / "rebuild-rc").write_text("1")
    box.run()
    (box.stub / "rebuild-rc").write_text("0")
    box.run()
    assert box.head() == new
    assert not (box.state / "failed").exists()


def unsigned(box):
    box.push("unsigned", signed=False)


def rewound(box):
    """origin force-pushed back to an older, validly signed commit."""
    box.push("second")
    box.run()
    git(box.origin, "reset", "-q", "--hard", "HEAD~1")
    (box.stub / "calls").unlink()
    (box.stub / "mail").unlink()


def needs_a_compiler(box):
    box.push("second")
    (box.stub / "plan").write_text(
        "these 1 derivations will be built:\n  /nix/store/0123456789abcdfghijklmnpqrsvwxyz-gcc-14.3.0.drv\n"
    )


# Only a commit that passed verification is ever evaluated, and then only dry.
@pytest.mark.parametrize(
    "setup, evaluations", [(unsigned, 0), (rewound, 0), (needs_a_compiler, 1)]
)
def test_refuses_without_building(box, setup, evaluations):
    setup(box)
    old = box.head()
    assert box.run().returncode == 0
    assert len(box.calls("nix build --dry-run")) == evaluations
    assert box.calls("nixos-rebuild") == []
    assert box.head() == old
    assert ["REFUSED" in m for m in box.mails()] == [True]
