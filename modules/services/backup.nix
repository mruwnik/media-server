{ config, lib, pkgs, ... }:

let
  primaryUser = config.ahiru.primaryUser.name;
  filenSdkVersion = "0.3.12";
  backupRoot = "/media/data/backups";

  # `filen-backup report` / `filen-backup accept <path> | --all` (see README).
  filenBackupCli = pkgs.writeShellScriptBin "filen-backup" ''
    set -euo pipefail
    case "''${1:-}" in
      report)
        cat /var/lib/filen/report.tsv
        ;;
      accept)
        [ $# -eq 2 ] || { echo "usage: filen-backup accept <path under ${backupRoot}> | --all" >&2; exit 2; }
        as_owner=()
        [ "$(id -u)" = 0 ] && as_owner=(${pkgs.util-linux}/bin/runuser -u ${primaryUser} --)
        # The lock keeps a running upload from overwriting the manifest.
        "''${as_owner[@]}" ${pkgs.util-linux}/bin/flock /var/lib/filen/lock \
          ${pkgs.nodejs_22}/bin/node ${./filen_backup.js} accept ${backupRoot} /var/lib/filen "''${2#${backupRoot}}" \
          | tee >(${pkgs.systemd}/bin/systemd-cat -t filen-backup-accept)
        ;;
      *)
        echo "usage: filen-backup report | accept <path under ${backupRoot}> | --all" >&2
        exit 2
        ;;
    esac
  '';
in
{
  # ============================================================
  # Backup - Filen (end-to-end encrypted cloud), upload-only
  # ============================================================
  # filen_backup.js uploads files from /media/data/backups that the cloud
  # has never had, and nothing else. No Filen sync mode guarantees that
  # (localBackup and localToCloud re-upload changed files over the cloud
  # copy), and the local tree is writable over NFS. Local or cloud-side
  # changes and deletions only land in /var/lib/filen/report.tsv, which
  # tests/checks/backups.sh alerts on when new; `filen-backup accept` marks
  # local changes as seen.
  # Credentials stored in /etc/filen-secrets (copy secrets/filen.yaml to Pi)

  environment.systemPackages = [ pkgs.nodejs_22 filenBackupCli ];

  systemd.tmpfiles.rules = [
    "d /media/data/backups 0755 ${primaryUser} users -"
    "d /media/data/backups/ahiru-state 0700 ${primaryUser} users -"
    "d /media/data/.ahiru-state-staging 0700 root root -"
    "d /var/lib/filen 0700 ${primaryUser} users -"
  ];

  systemd.services.filen-sync = {
    description = "Upload new backup files to Filen";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = "/media/data";

    path = [ pkgs.nodejs_22 pkgs.util-linux ];

    serviceConfig = {
      Type = "oneshot";
      User = primaryUser;
      Group = "users";
      WorkingDirectory = "/var/lib/filen";
      Environment = "HOME=/var/lib/filen";
      ExecStart = pkgs.writeShellScript "filen-sync" ''
        set -euo pipefail

        installed=$(node -p 'require("./node_modules/@filen/sdk/package.json").version' 2>/dev/null || true)
        if [ "$installed" != ${filenSdkVersion} ]; then
          npm install --save-exact @filen/sdk@${filenSdkVersion}
        fi

        if [ ! -f /etc/filen-secrets ]; then
          echo "Error: /etc/filen-secrets not found"
          exit 1
        fi
        FILEN_EMAIL=$(${pkgs.yq}/bin/yq -r '.filen_user' /etc/filen-secrets)
        FILEN_PASSWORD=$(${pkgs.yq}/bin/yq -r '.filen_password' /etc/filen-secrets)
        export FILEN_EMAIL FILEN_PASSWORD

        flock /var/lib/filen/lock \
          node ${./filen_backup.js} sync /var/lib/filen/node_modules ${backupRoot} /backups /var/lib/filen
      '';
    };
  };

  systemd.timers.filen-sync = {
    description = "Regular upload to Filen";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/15";
      Persistent = true;
    };
  };

  # ============================================================
  # Service state -> /media/data/backups/ahiru-state (then Filen)
  # ============================================================
  # Archives state that lives outside backups/ so filen-sync uploads it. The
  # uploader never overwrites, so each archive gets a new dated name, written
  # only when its content changed (sorted tar + gzip -n are byte-stable), and
  # built outside the uploaded tree so a half-written file is never seen.
  # Locally only the newest two per source are kept; the cloud keeps all.
  # Copied live: an sqlite file caught mid-write can be torn. Left out as
  # re-creatable: acme certs, samba passdb, crowdsec, caches, mpd.db/state,
  # /var/lib/nixos.
  systemd.services.ahiru-state-backup = {
    description = "Archive service state into the Filen backup tree";
    unitConfig.RequiresMountsFor = "/media/data";
    path = [ pkgs.gnutar pkgs.gzip pkgs.diffutils ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 19;
      IOSchedulingClass = "idle";
      ProtectSystem = "strict";
      ReadWritePaths = [ "/media/data/backups/ahiru-state" "/media/data/.ahiru-state-staging" ];
      PrivateTmp = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
    };
    script = ''
      set -euo pipefail
      stage=/media/data/.ahiru-state-staging
      dest=/media/data/backups/ahiru-state
      archive() {
        local name="$1"; shift
        local new="$stage/$name.tar.gz" dir="$dest/$name" rc=0 latest
        tar -C / --sort=name --warning=no-file-changed --use-compress-program="gzip -n" \
          -cf "$new" "$@" || rc=$?
        # tar exits 1 when a file changed while being read; the copy is still usable.
        [ "$rc" -le 1 ]
        mkdir -p "$dir"
        # dan-only: filen-sync runs as dan; these hold MCP tokens and the flood secret.
        chown ${primaryUser}:users "$dir" "$new"
        chmod 0700 "$dir"
        chmod 0600 "$new"
        latest=$(ls -1 "$dir" | tail -1)
        if [ -n "$latest" ] && cmp -s "$new" "$dir/$latest"; then
          rm "$new"
          return
        fi
        mv "$new" "$dir/$(date +%Y%m%dT%H%M%S).tar.gz"
        ls -1 "$dir" | head -n -2 | sed "s|^|$dir/|" | xargs -r rm --
      }
      for repo in /media/data/git/repos/*/*.git; do
        owner=$(basename "$(dirname "$repo")")
        archive "git-$owner-$(basename "$repo" .git)" "''${repo#/}"
      done
      archive calendar --exclude=.Radicale.cache --exclude=.Radicale.lock media/data/calendar
      archive mpd --exclude=mpd.db --exclude=state var/lib/mpd
      archive mcp --exclude=.venv --exclude=.cache var/lib/mcp
      archive mympd --exclude=cover var/lib/private/mympd
      archive calibre-web var/lib/calibre-web
      archive flood var/lib/flood
    '';
  };

  systemd.timers.ahiru-state-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:40:00";
      Persistent = true;
    };
  };
}
