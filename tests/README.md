# ahiru test battery

Bash health checks for the components on the Pi, plus a split-out notifier.
Modelled on `../../maip-server/provision/monitoring`: small composable check
scripts under `checks/`, a `diagnostics.sh` that runs them all, and a `notify.sh`
that delivers alerts.

**Output contract:** the human report goes to **stderr**; **stdout carries only
the failure lines** (empty when healthy). So any checker (or subset) pipes
straight into the notifier:

```sh
diagnostics.sh | notify.sh "ahiru health"
```

## Layout

```
tests/
  lib.sh            helpers (check_http/check_up/check_content/check_ctype/check_cmd),
                    coloured PASS/FAIL/SKIP, -u parsing, finish (failure payload → stdout)
  checks/
    systemd.sh      services active + no failed units + scheduled timers armed
    calibre.sh      library populated, covers render, write access (regression guards)
    media.sh        mympd, flood, radicale (PROPFIND), mcp (OAuth metadata)
    mpd.sh          control port :6600 + HTTP stream :8030 (WARN when idle)
    torrent.sh      rtorrent rpc socket
    backups.sh      filen-sync timer armed + last run success + recent
    resources.sh    CPU temp + memory (fail past thresholds) + load (WARN)
    host.sh         disk usage + disk SMART vs baseline + disk temp (WARN 55, fail 60)
                    + under-voltage/throttling
    deploy.sh       running system == origin/master; fails once a commit waits > 26h
    public.sh       blog/portal/auth-gate via the real domains (DNS+TLS)  [takes -u]
    wan.sh          ahiru.pl/media/git A records == the Pi's egress IP (stale DNS after an
                    ISP IP change). Pi-only
    security.sh     compromise tripwires (outbound from service users, blocked
                    rtorrent destinations, execs by services via auditd) and
                    crowdsec's file access + stale local config
    log-review.sh   daily: Claude reads yesterday's log-review digest (key in
                    /etc/anthropic-api-key; SKIPs without it). Not hourly: paid call
  diagnostics.sh    runs every checks/*.sh, aggregates, prints OVERALL verdict
  external.sh       laptop entrypoint → checks/public.sh
  notify.sh         reads stdin, sends to email (msmtp) + Discord; no-op on empty
```

Each `checks/*.sh` is standalone and ends with `finish`, so it can be run alone
or in any combination.

## Usage

```bash
# Public surface, from your laptop:
./tests/external.sh [-u USER:PASS]

# Full checker, on the Pi:
ssh ahiru.pl 'cd ~/nixos && ./tests/diagnostics.sh [-u USER:PASS]'

# Check + alert (silent unless something failed):
ssh ahiru.pl 'cd ~/nixos && ./tests/diagnostics.sh | ./tests/notify.sh "ahiru health"'

# A SUBSET (e.g. what an hourly monitor might run):
ssh ahiru.pl 'cd ~/nixos && { ./tests/checks/systemd.sh; ./tests/checks/backups.sh; } | ./tests/notify.sh "ahiru hourly"'
```

`-u USER:PASS` is the shared basic-auth credential (`/etc/shared-htpasswd`); it
enables the authenticated route checks. Nothing is stored — pass it only when
you want those checks.

## Notes

- `notify.sh` spools mail that fails to send to `/var/lib/health-check/mail-spool`
  and resends it on its next run (the hourly health-check always calls it).
- `notify.sh` takes the email from `$NOTIFY_EMAIL`/`$MAILTO`, else `notify_email`
  in `/etc/monitoring-config`; Discord from `$DISCORD_WEBHOOK_URL` or
  `/etc/ahiru-discord-webhook`. Each channel self-guards and is skipped if
  unconfigured.
- `calibre.sh`'s write check drops to the `calibre` user (needs passwordless
  `sudo`; `SKIP`s otherwise). Covers/library/language checks guard the bugs
  fixed in `6aade67`.
- `mpd.sh` expects `:8030` to be streaming — it `FAIL`s when nothing is playing.
- **Used by `monitoring.nix`:** the hourly health-check copies this `tests/`
  tree into the nix store and runs the subset
  `systemd calibre media mpd torrent backups resources host public wan security`, piping the
  failures to `notify.sh`. It replaced the old inline alerting +
  `/root/test-services.sh`. Thresholds + `notify_email` come from
  `/etc/monitoring-config`. No dedup — a persistent failure re-alerts hourly.
  A separate `log-review-llm` timer (01:00) runs `checks/log-review.sh` alone and
  mails `[ahiru] daily log review`.
```
