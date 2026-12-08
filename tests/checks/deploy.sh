#!/usr/bin/env bash
# deploy.sh — the running system is the commit origin/master points at.
set -uo pipefail
cd "$(dirname "$0")/.."
. ./lib.sh

# The nightly deploy (updates.nix) retries a failing commit quietly; this is
# what speaks up when one has waited longer than a night plus the timer's jitter.
STUCK_HOURS=26

section "deploy"
# Asked of GitHub rather than read from ~/nixos: a deployer that can't fetch
# would otherwise look up to date.
remote=$(timeout 30 git ls-remote https://github.com/mruwnik/media-server.git refs/heads/master 2>/dev/null | cut -f1)
# Unknown when the system was built from a path: or a dirty tree.
running=$(/run/current-system/sw/bin/nixos-version --configuration-revision 2>/dev/null)
running=${running:-unknown}
state=/var/lib/health-check/deploy-pending
now=$(date +%s)

if [ -z "$remote" ]; then
    skip "running origin/master" "can't reach GitHub"
elif [ "$running" = "$remote" ]; then
    pass "running origin/master (${remote:0:7})"
    [ -w "${state%/*}" ] && rm -f "$state"
else
    read -r seen since 2>/dev/null <"$state"
    if [ "${seen:-}" != "$remote" ]; then
        since=$now
        [ -w "${state%/*}" ] && echo "$remote $since" >"$state"
    fi
    hours=$(( (now - since) / 3600 ))
    if [ "$hours" -lt "$STUCK_HOURS" ]; then
        pass "origin/master ${remote:0:7} awaits the nightly deploy (${hours}h; running ${running:0:7})"
    else
        fail "deploy stuck" "origin/master ${remote:0:7} undeployed for ${hours}h; running ${running:0:7} (journalctl -u nixos-update-check)"
    fi
fi

finish
