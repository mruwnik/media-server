#!/usr/bin/env bash
# backups.sh — the filen-sync backup is armed, last ran successfully, ran
# recently, and found no files that changed or vanished on either side (it
# never propagates those, only reports them). A silently-stalled backup is the
# classic "looks healthy, isn't".
set -uo pipefail
cd "$(dirname "$0")/.."
. ./lib.sh

UNIT=filen-sync
MAX_AGE_MIN=60   # timer fires every 15 min; allow ~4 cycles of slack

section "backups (filen-sync)"

check_cmd "$UNIT.timer armed" systemctl is-active --quiet "$UNIT.timer"

now=$(date +%s)
state=$(systemctl show "$UNIT.service" -p ActiveState --value 2>/dev/null)

# A backup running *right now* is the strongest freshness signal there is — but
# systemd blanks Result and ExecMainExitTimestamp for the duration of an active
# run (they describe the main process, which hasn't exited yet). The hourly
# health-check collides with filen-sync's :00 timer tick every hour, so reading
# those mid-flight yields a bogus "never ran". So: an in-progress run counts as
# healthy, unless it has been running far longer than a backup ever should —
# the service is a no-timeout oneshot, so a genuinely stuck sync hangs forever
# and this branch is the only thing that would catch it.
case "$state" in
    active | activating | reloading)
        # ExecMainStartTimestamp tracks the *current* run's start. (Don't use
        # ActiveEnterTimestamp here — a oneshot never cleanly enters "active",
        # so it's empty or stale mid-run.)
        started=$(systemctl show "$UNIT.service" -p ExecMainStartTimestamp --value 2>/dev/null)
        # Empty while ExecStartPre runs; `date -d ""` would read it as midnight.
        start_s=$(date -d "${started:-invalid}" +%s 2>/dev/null || echo 0)
        run_min=$(( (now - start_s) / 60 ))
        if [ "$start_s" -eq 0 ]; then
            pass "backup starting"
        elif [ "$run_min" -gt "$MAX_AGE_MIN" ]; then
            fail "backup stuck" "running ${run_min}m (> ${MAX_AGE_MIN}m)"
        else
            pass "backup in progress (${run_min}m)"
        fi
        ;;
    *)
        res=$(systemctl show "$UNIT.service" -p Result --value 2>/dev/null)
        if [ "$res" = success ]; then pass "last run result: success"
        else fail "$UNIT result" "${res:-unknown}"; fi

        # Recency from the last completion timestamp.
        ts=$(systemctl show "$UNIT.service" -p ExecMainExitTimestamp --value 2>/dev/null)
        if [ -n "$ts" ]; then
            last=$(date -d "$ts" +%s 2>/dev/null || echo 0)
            age_min=$(( (now - last) / 60 ))
            if [ "$last" -gt 0 ] && [ "$age_min" -le "$MAX_AGE_MIN" ]; then
                pass "last backup ${age_min}m ago"
            else
                fail "backup stale" "last success ${age_min}m ago (> ${MAX_AGE_MIN}m)"
            fi
        else
            fail "backup" "no completion timestamp (never ran?)"
        fi
        ;;
esac

REPORT=/var/lib/filen-backup/report.tsv
STATE=/var/lib/health-check
PREV=$STATE/filen-report.prev.tsv
REMINDED=$STATE/filen-report.reminded
if [ ! -r "$REPORT" ]; then
    skip "backup differences" "no readable $REPORT yet"
else
    # Alert once per new difference (vs the last check), plus a daily
    # reminder while any remain; `filen-backup accept` clears local ones.
    new=$(sort "$REPORT" | comm -23 - <(sort "$PREV" 2>/dev/null || true))
    total=$(grep -c . "$REPORT" || true)
    for kind in $(printf '%s\n' "$new" | cut -f1 | sort -u); do
        n=$(printf '%s\n' "$new" | grep -c "^$kind	")
        eg=$(printf '%s\n' "$new" | grep "^$kind	" | head -3 | cut -f2 | paste -sd, -)
        fail "backup: $n new file(s) $kind (not propagated; filen-backup report / accept)" "$eg"
    done
    [ -n "$new" ] && [ -w "$STATE" ] && touch "$REMINDED"
    if [ -z "$new" ] && [ "$total" -gt 0 ] && [ -n "$(find "$REMINDED" -mmin -1440 2>/dev/null)" ]; then
        pass "backup: $total known difference(s), reminded within the day"
    elif [ -z "$new" ] && [ "$total" -gt 0 ]; then
        fail "backup: $total unaccepted difference(s) still pending" "filen-backup report"
        [ -w "$STATE" ] && touch "$REMINDED"
    elif [ "$total" -eq 0 ]; then
        pass "backup: local and cloud agree with the upload manifest"
    fi
    # Only the monitor (root) advances the baseline; a manual run just shows.
    [ -w "$STATE" ] && cp "$REPORT" "$PREV"
fi

# The backups hold taxes, mail and service secrets: only the owner, root and
# the uploader get in. rumun stands for group `users`, nobody for everyone else.
if sudo -n true 2>/dev/null; then
    for u in nobody rumun mcp calibre; do
        open=$(for d in /media/data/backups/*/ /media/data/git-mirrors; do
            can "$u" -x "$d" && echo "$d"; done | paste -sd ' ' -)
        if [ -z "$open" ]; then pass "$u is kept out of the backups"
        else fail "$u can enter backups" "$open"; fi
    done
else
    skip "backup privacy" "needs passwordless sudo"
fi

finish
