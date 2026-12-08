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
fi

# Execs by services that never exec (audit key svc-exec), minus rtorrent's
# start-up shell calls and the lock check forked by its ExecStartPre (its other
# helpers are coreutils, excluded in the rule), and radicale's start-up log line
# (platform.platform() runs `uname -p`), the preStart scripts of mpd and
# nginx, whose parent is the unit script's shell rather than systemd, and
# logrotate's weekly gzip of nginx logs (nixpkgs gzip is a bash wrapper).
if ! auditctl -s >/dev/null 2>&1; then
    skip "service execs" "auditctl needs root"
else
    # Without a tty ausearch only reads the logs given --input-logs.
    # shellcheck disable=SC2046  # date and time are two ausearch arguments
    execs=$(LC_ALL=C ausearch --input-logs -k svc-exec -i -ts $(LC_ALL=C date -d -65min '+%x %T') 2>/dev/null \
        | awk 'BEGIN { RS = "----" }
               match($0, / uid=[^ ]+/) { u = substr($0, RSTART + 5, RLENGTH - 5) }
               match($0, /argc=[0-9]+ [^\n]*/) { print u ": " substr($0, RSTART, RLENGTH) }' \
        | sed -E 's/argc=[0-9]+ a0=//; s/ a[0-9]+=/ /g' \
        | grep -vE '^torrents: (sh -c "?(mkdir -p |echo >)/media/data/Unsorted/|/nix/store/[^ ]*-procps-[^ /]*/bin/pidof rtorrent ?$)|^radicale: uname -p ?$|^mpd: install -m 600 /nix/store/[^ ]*-mpd\.conf /run/mpd/mpd\.conf ?$|^nginx: /nix/store/[^ ]*-nginx-[^ /]*/bin/nginx -c /nix/store/[^ ]*-nginx\.conf -t ?$|^nginx: (/nix/store/[^ ]*-bash-[^ /]*/bin/bash -e )?/nix/store/[^ ]*-gzip-[^ /]*/bin/gzip ?$' \
        | cut -c1-100 | top5)
    if [ -z "$execs" ]; then pass "no execs by rtorrent/nginx/mpd/radicale"
    else fail "service executed a program" "$execs"; fi
fi

# crowdsec parses attacker-written lines, so it gets nginx's logs by ACL and
# not group nginx, which would also open the TLS keys.
if ! sudo -n true 2>/dev/null; then
    skip "crowdsec file access" "needs passwordless sudo"
else
    unreadable=$(sudo -n -u crowdsec sh -c 'for f in /var/log/nginx/access.log /var/log/nginx/error.log; do test -r "$f" || echo "$f"; done' | paste -sd ' ' -)
    if [ -z "$unreadable" ]; then pass "crowdsec can read the nginx logs"
    else fail "crowdsec cannot read nginx logs (bans stop)" "$unreadable"; fi

    keys=$(sudo -n -u crowdsec sh -c 'for k in /var/lib/acme/*/key.pem; do test -r "$k" && echo "$k"; done' | paste -sd ' ' -)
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
    writable=$(sudo -n -u mcp sh -c 'for p in /var/lib/mcp /var/lib/mcp/repo /var/lib/mcp/repo/src /var/lib/mcp/repo/.venv /var/lib/mcp/repo/.git; do test -w "$p" && echo "$p"; done' | paste -sd ' ' -)
    if [ -z "$own$writable" ]; then pass "mcp cannot write its own code"
    else fail "mcp can write its own code" "$own $writable"; fi
fi

finish
