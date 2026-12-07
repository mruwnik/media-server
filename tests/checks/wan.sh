#!/usr/bin/env bash
# wan.sh — the public A records still point at the IP the Pi actually leaves
# the network from. The ISP can hand out a new WAN IP at any time and there is
# no DDNS; a stale record means a public outage and, once the old IP is
# reassigned, someone else receiving ahiru.pl traffic. Pi-only: from a laptop
# the egress IP is the laptop's.
set -uo pipefail
cd "$(dirname "$0")/.."
. ./lib.sh

section "WAN IP (public DNS vs egress)"

egress=$(curl -s --max-time 10 https://api.ipify.org 2>/dev/null)
if [ -z "$egress" ]; then
    warn "egress IP lookup failed" "api.ipify.org gave nothing"
    finish
    exit
fi

for name in ahiru.pl media.ahiru.pl git.ahiru.pl; do
    # A public resolver, not blocky: blocky maps media.ahiru.pl to the LAN IP.
    dns=$(dig +short +time=5 +tries=2 @1.1.1.1 "$name" A 2>/dev/null | tail -1)
    if [ -z "$dns" ]; then
        warn "$name DNS lookup failed"
    elif [ "$dns" = "$egress" ]; then
        pass "$name A = egress IP ($egress)"
    else
        fail "$name A record is $dns but the Pi's egress IP is $egress" "update DNS at kru.pl (or the line is now CGNAT)"
    fi
done

finish
