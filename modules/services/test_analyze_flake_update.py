import pytest

from analyze_flake_update import apply_hint, classify, lag_lines, parse_plan, subject_for

CLOSURE = {
    "linux-rpi-6.6.51",
    "linux-rpi-6.6.51-modules",
    "dbus-1",
    "dbus-1.14.10",
    "nginx.conf",
    "openssl-3.0.14",
    "curl-8.20.0",
}


def bucket(rebuild):
    new_versions, hash_only = classify([rebuild], CLOSURE)
    return {"new": [r for _, _, r in new_versions], "hash": [r for _, _, r in hash_only]}


@pytest.mark.parametrize(
    "rebuild, expected",
    [
        ("openssl-3.0.15", {"new": ["openssl-3.0.15"], "hash": []}),
        ("curl-8.20.0", {"new": [], "hash": ["curl-8.20.0"]}),
        # Build-time intermediate of an unchanged kernel: same version.
        ("linux-rpi-6.6.51-modules-shrunk", {"new": [], "hash": ["linux-rpi-6.6.51-modules-shrunk"]}),
        ("linux-rpi-6.6.60-modules-shrunk", {"new": ["linux-rpi-6.6.60-modules-shrunk"], "hash": []}),
        # Generated config, not packages.
        ("dbus-1", {"new": [], "hash": []}),
        ("nginx.conf", {"new": [], "hash": []}),
        ("dbus-1.14.11", {"new": ["dbus-1.14.11"], "hash": []}),
        ("not-in-closure-1.0", {"new": [], "hash": []}),
    ],
)
def test_classify(rebuild, expected):
    assert bucket(rebuild) == expected


def test_classify_reports_a_multi_output_package_once():
    new_versions, _ = classify(["openssl-3.0.15-bin", "openssl-3.0.15", "openssl-3.0.15-dev"], CLOSURE)
    assert [(pkg, ver) for pkg, ver, _ in new_versions] == [("openssl", "3.0.15")]


PLAN = """\
building the system configuration...
these 2 derivations will be built:
  /nix/store/0123456789abcdfghijklmnpqrsvwxyz-nginx.conf.drv
  /nix/store/0123456789abcdfghijklmnpqrsvwxyz-rtorrent-0.16.25.drv
these 2 paths will be fetched (3.6 MiB download, 10.8 MiB unpacked):
  /nix/store/0123456789abcdfghijklmnpqrsvwxyz-nginx-1.30.8
  /nix/store/0123456789abcdfghijklmnpqrsvwxyz-openssl-4.0.4
"""


@pytest.mark.parametrize(
    "plan, expected",
    [
        (PLAN, (["nginx.conf", "rtorrent-0.16.25"], ["nginx-1.30.8", "openssl-4.0.4"])),
        ("building the system configuration...\n", ([], [])),
    ],
)
def test_parse_plan_separates_built_from_fetched(plan, expected):
    assert parse_plan(plan) == expected


@pytest.mark.parametrize(
    "lag, expected",
    [
        ({}, []),
        (
            {"python3": {"pinned": "3.13.18", "channel": "3.13.19"}},
            ["=== Behind nixos-26.05 ===", "  python3: 3.13.18 -> 3.13.19"],
        ),
    ],
)
def test_lag_lines(lag, expected):
    assert [line for line in lag_lines(lag) if line and not line.startswith("(")] == expected


@pytest.mark.parametrize(
    "changes, lag, subject",
    [
        ({}, {}, "No upstream updates"),
        ({}, {"python3": {}}, "No upstream updates; 1 package(s) behind nixos-26.05"),
    ],
)
def test_subject_for_a_quiet_day_mentions_channel_lag(changes, lag, subject):
    assert subject_for(changes, [], [], [], 0, lag) == subject


@pytest.mark.parametrize(
    "inputs, command",
    [
        (["nixpkgs"], "nix flake update nixpkgs"),
        (["nixpkgs", "sops-nix"], "nix flake update nixpkgs sops-nix"),
    ],
)
def test_apply_hint_bumps_only_changed_inputs_and_pushes(inputs, command):
    hint = "\n".join(apply_hint(inputs, []))
    assert command in hint
    assert "git push" in hint


@pytest.mark.parametrize(
    "rebuilds, warns",
    [
        (["linux-rpi-6.6.51-modules-shrunk"], True),
        (["openssl-3.0.15"], False),
    ],
)
def test_apply_hint_warns_about_kernel_rebuild(rebuilds, warns):
    assert ("kernel" in "\n".join(apply_hint(["nixpkgs"], rebuilds)).lower()) is warns
