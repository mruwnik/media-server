#!/usr/bin/env bash
# security.sh — compromise tripwires. See modules/services/security.nix.
set -uo pipefail
cd "$(dirname "$0")/.."
. ./lib.sh

section "security"

top5() { sort | uniq -c | sort -rn | head -5 | awk '{c = $1; $1 = ""; print substr($0, 2) " x" c}' | paste -sd ' ' -; }

# Flows logged by the out-watch/out-block chains. 65min overlaps the hourly run
# so nothing slips between runs; mcp is excluded since it has legit callers.
if ! journalctl -k -n 1 >/dev/null 2>&1; then
    skip "outbound from service users" "kernel journal needs root"
else
    klog=$(journalctl -k --since "-65min" -o cat 2>/dev/null)
    hits=$(printf '%s\n' "$klog" \
        | grep -oE 'out-watch (nginx|mpd|radicale): .*DST=[^ ]+.*DPT=[0-9]+' \
        | sed -E 's/out-watch ([a-z]+): .*DST=([^ ]+).*DPT=([0-9]+)/\1->\2:\3/' | top5)
    if [ -z "$hits" ]; then pass "no outbound from nginx/mpd/radicale"
    else fail "outbound from service user" "$hits"; fi

    blocked=$(printf '%s\n' "$klog" | grep -oE 'out-block rtorrent: .*DST=[^ ]+( .*DPT=[0-9]+)?' \
        | sed -E 's/.*DST=([^ ]+)(.*DPT=([0-9]+))?.*/\1:\3/' | top5)
    if [ -z "$blocked" ]; then pass "no blocked rtorrent destinations"
    else fail "rtorrent tried our LAN or an admin port" "$blocked"; fi

    # Loopback is unlogged bar DNS, which blocky would carry off the box. A
    # warning until a few weeks show these three really never resolve a name.
    dns=$(printf '%s\n' "$klog" | grep -oE 'lo-dns [a-z]+: ' | top5)
    if [ -z "$dns" ]; then pass "no DNS lookups by nginx/mpd/radicale"
    else warn "DNS lookup by a service that resolves nothing" "$dns"; fi
fi

# Execs by services that have no business running programs (audit key
# svc-exec). The kernel rules record every one, start-up included: an exemption
# there by parent pid or by binary is one an intruder can use (reparent to pid
# 1; coreutils is a single binary for mv, cat, cp, dd ...). What is expected is
# listed by whole command line in svc-exec.expected instead.
if ! auditctl -s >/dev/null 2>&1; then
    skip "service execs" "auditctl needs root"
else
    # A rule auditctl rejects can keep the rest from loading. Two per user:
    # 64-bit and 32-bit syscalls.
    loaded=$(auditctl -l | grep -c 'key=svc-exec')
    if [ "$loaded" -eq 14 ]; then pass "exec tripwire rules loaded"
    else fail "exec tripwire rules missing" "$loaded of 14 loaded (auditctl -l)"; fi

    expected=$(grep -vE '^(#|$)' checks/svc-exec.expected | sed 's|STORE|/nix/store/[^ /]+|g' | paste -sd '|' -)
    # Without a tty ausearch only reads the logs given --input-logs.
    # shellcheck disable=SC2046  # date and time are two ausearch arguments
    execs=$(LC_ALL=C ausearch --input-logs -k svc-exec -i -ts $(LC_ALL=C date -d -65min '+%x %T') 2>/dev/null \
        | awk 'BEGIN { RS = "----" }
               match($0, / uid=[^ ]+/) { u = substr($0, RSTART + 5, RLENGTH - 5) }
               match($0, /argc=[0-9]+ [^\n]*/) { print u ": " substr($0, RSTART, RLENGTH) }' \
        | sed -E 's/argc=[0-9]+ a0=//; s/ a[0-9]+=/ /g' \
        | grep -vE "^($expected)" | cut -c1-100)
    alerts=$(printf '%s\n' "$execs" | grep -E '^(torrents|nginx|mpd|radicale): ' | top5)
    if [ -z "$alerts" ]; then pass "no execs by rtorrent/nginx/mpd/radicale"
    else fail "service executed a program" "$alerts"; fi
    # Watched since 2026-12; a warning until their normal set is known.
    seen=$(printf '%s\n' "$execs" | grep -E '^(mcp|calibre|crowdsec): ' | top5)
    if [ -z "$seen" ]; then pass "no unlisted execs by mcp/calibre/crowdsec"
    else warn "unlisted exec by mcp/calibre/crowdsec" "$seen"; fi
fi

# crowdsec parses attacker-written lines, so it gets nginx's logs by ACL and
# not group nginx, which would also open the TLS keys.
if ! sudo -n true 2>/dev/null; then
    skip "crowdsec file access" "needs passwordless sudo"
else
    unreadable=$(for f in /var/log/nginx/access.log /var/log/nginx/error.log; do
        can crowdsec -r "$f" || echo "$f"; done | paste -sd ' ' -)
    if [ -z "$unreadable" ]; then pass "crowdsec can read the nginx logs"
    else fail "crowdsec cannot read nginx logs (bans stop)" "$unreadable"; fi

    keys=$(sudo -n find /var/lib/acme -name key.pem | while read -r k; do
        can crowdsec -r "$k" && echo "$k"; done | paste -sd ' ' -)
    if [ -z "$keys" ]; then pass "crowdsec cannot read TLS keys"
    else fail "crowdsec can read TLS keys" "$keys"; fi

    # Local parsers/scenarios are links named after their store hash; one left
    # from an older generation can shadow the current file of the same item.
    stale=$(sudo -n find /etc/crowdsec -type l -lname '/nix/store/*' \
        | while read -r l; do grep -qF "'$l'" /etc/tmpfiles.d/10-crowdsec.conf || echo "$l"; done | paste -sd ' ' -)
    if [ -z "$stale" ]; then pass "no stale crowdsec local config"
    else fail "stale crowdsec parser/scenario links" "$stale"; fi
fi

# The MCP server faces the internet; code it could rewrite would outlive a
# restart and the signed-deploy check (mcp.nix).
if ! sudo -n true 2>/dev/null; then
    skip "mcp code ownership" "needs passwordless sudo"
else
    own=$(sudo -n find /var/lib/mcp -maxdepth 0 ! -user root; \
          sudo -n find /var/lib/mcp/repo \( -user mcp -o -perm -o+w ! -type l \) -print -quit)
    writable=$(for p in /var/lib/mcp /var/lib/mcp/repo /var/lib/mcp/repo/src /var/lib/mcp/repo/.venv /var/lib/mcp/repo/.git; do
        can mcp -w "$p" && echo "$p"; done | paste -sd ' ' -)
    if [ -z "$own$writable" ]; then pass "mcp cannot write its own code"
    else fail "mcp can write its own code" "$own $writable"; fi
fi

finish
