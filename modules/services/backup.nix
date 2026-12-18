{ config, lib, pkgs, ... }:

let
  primaryUser = config.ahiru.primaryUser.name;
  backupRoot = "/media/data/backups";
  stateDir = "/var/lib/filen-backup";

  # filen_backup.js + the locked @filen/sdk tree, built reproducibly instead of
  # a runtime `npm install` (no install scripts in the tree).
  filenBackup = pkgs.buildNpmPackage {
    pname = "filen-backup";
    version = "1.0.0";
    src = ./filen-backup;
    npmDepsHash = "sha256-XWWFXe2r1wgEimO/KcyXZFwoSGCLylDUWQcDPkFohZE=";
    npmFlags = [ "--ignore-scripts" ];
    dontNpmBuild = true;
    installPhase = ''
      mkdir -p $out/lib/filen-backup
      cp -r node_modules filen_backup.js $out/lib/filen-backup/
    '';
  };
  filenBackupJs = "${pkgs.nodejs}/bin/node ${filenBackup}/lib/filen-backup/filen_backup.js";

  # Each tree under backups/ (taxes, mail, service secrets) is for its owner,
  # root and the uploader only. Its top directory is the gate, re-asserted on
  # every run; the walk that clears older grants below it runs once, since new
  # files inherit the default ACL.
  # The uploader runs as `filen` with read-only access via ACLs. A file
  # created 0600 gets a --- mask, so files changed since the last pass are
  # re-granted before every upload.
  filenAcl = pkgs.writeShellScript "filen-backup-acl" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.acl pkgs.findutils pkgs.coreutils pkgs.util-linux ]}
    mountpoint -q /media/data && [ -d ${backupRoot} ] || exit 0
    mkdir -p ${stateDir}/private
    setfacl -d -m g::---,o::--- ${backupRoot}
    for tree in ${backupRoot}/*/; do
      tree=''${tree%/}
      # find would follow it out of the backups.
      [ ! -L "$tree" ] || continue
      name=''${tree##*/}
      acl=u:filen:rX,u:${primaryUser}:rX,g::---,o::---,m::rX
      [ "$name" != nadia ] || acl=u:nadia:rX,$acl
      depth=(-maxdepth 0)
      [ -e "${stateDir}/private/$name" ] || depth=()
      find "$tree" "''${depth[@]}" \( -type d -o -type f \) -exec setfacl -b -m "$acl" {} +
      find "$tree" "''${depth[@]}" -type d -exec setfacl -k -d -m "$acl" {} +
      touch "${stateDir}/private/$name"
    done
    stamp=${stateDir}/.acl-stamp
    newer=()
    [ -e "$stamp" ] && newer=(-cnewer "$stamp")
    find ${backupRoot} \( -type d -o -type f \) "''${newer[@]}" -exec setfacl -m u:filen:rX,m::rX {} +
    find ${backupRoot} -type d "''${newer[@]}" -exec setfacl -d -m u:filen:rX {} +
    # After, not before: setfacl itself bumps ctime.
    touch "$stamp"
  '';

  # `filen-backup report | ls [cloud path] | accept <path> | --all` (see README).
  filenBackupCli = pkgs.writeShellScriptBin "filen-backup" ''
    set -euo pipefail
    [ "$(id -u)" = 0 ] || exec /run/wrappers/bin/sudo "$0" "$@"
    case "''${1:-}" in
      report)
        cat ${stateDir}/report.tsv
        ;;
      ls)
        [ $# -le 2 ] || { echo "usage: filen-backup ls [cloud path, default /backups]" >&2; exit 2; }
        shift
        # Same credential path as filen-sync, so the password never sits in argv,
        # env or sudo's log.
        exec ${pkgs.systemd}/bin/systemd-run --quiet --wait --pipe --collect \
          -p User=filen -p Group=filen -p LoadCredential=filen:/etc/filen-secrets \
          -p Environment=HOME=${stateDir} -p WorkingDirectory=${stateDir} \
          ${filenBackupJs} ls "$@"
        ;;
      accept)
        [ $# -eq 2 ] || { echo "usage: filen-backup accept <path under ${backupRoot}> | --all" >&2; exit 2; }
        # The lock keeps a running upload from overwriting the manifest.
        ${pkgs.util-linux}/bin/runuser -u filen -- ${pkgs.util-linux}/bin/flock ${stateDir}/lock \
          ${filenBackupJs} accept ${backupRoot} ${stateDir} "''${2#${backupRoot}}" \
          | tee >(${pkgs.systemd}/bin/systemd-cat -t filen-backup-accept)
        ;;
      *)
        echo "usage: filen-backup report | ls [cloud path] | accept <path under ${backupRoot}> | --all" >&2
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
  # copy). Local or cloud-side changes and deletions only land in
  # ${stateDir}/report.tsv, which tests/checks/backups.sh alerts on when
  # new; `filen-backup accept` marks local changes as seen.
  # Credentials: /etc/filen-secrets (root-only; deploy-secrets.sh copies
  # secrets/filen.yaml), handed to the unit as a systemd credential that
  # filen_backup.js reads itself. `filen-backup ls` lists the cloud the same way.

  environment.systemPackages = [ filenBackupCli ];

  users.users.filen = {
    isSystemUser = true;
    group = "filen";
    home = stateDir;
    description = "Filen backup uploader";
  };
  users.groups.filen = {};

  system.activationScripts.filenBackupAcl = lib.stringAfter [ "users" ] "${filenAcl}";

  systemd.tmpfiles.rules = [
    "d /media/data/backups 0755 ${primaryUser} users -"
    "d /media/data/backups/ahiru-state 0700 ${primaryUser} users -"
    "z /etc/filen-secrets 0600 root root -"
  ];

  systemd.services.filen-sync = {
    description = "Upload new backup files to Filen";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = "/media/data";

    environment.HOME = stateDir;

    serviceConfig = {
      Type = "oneshot";
      User = "filen";
      # A run uploads whole files and the longest so far took 1h10; a kill
      # mid-upload restarts that file, so stay far above any real one.
      TimeoutStartSec = "12h";
      Group = "filen";
      StateDirectory = "filen-backup";
      StateDirectoryMode = "0700";
      WorkingDirectory = stateDir;
      LoadCredential = "filen:/etc/filen-secrets";
      ExecStartPre = "+${filenAcl}";
      ExecStart = "${pkgs.util-linux}/bin/flock ${stateDir}/lock ${filenBackupJs} sync ${backupRoot} /backups ${stateDir}";

      CapabilityBoundingSet = "";
      LockPersonality = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      ProtectSystem = "strict";
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
      # Filen is on the internet; nothing here needs this host or the LAN.
      # DNS goes through nscd's socket.
      IPAddressDeny = [
        "127.0.0.0/8" "::1/128" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
        "169.254.0.0/16" "fe80::/10" "fc00::/7"
      ];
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
  # built in a staging dir the uploader skips, so it never sees half a file.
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
      ReadWritePaths = [ "/media/data/backups/ahiru-state" ];
      PrivateTmp = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
    };
    script = ''
      set -euo pipefail
      dest=/media/data/backups/ahiru-state
      # Same filesystem as dest, so the final mv is an atomic rename; the
      # uploader skips it.
      stage=$dest/.staging
      mkdir -p -m 0700 "$stage"
      archive() {
        local name="$1"; shift
        local new="$stage/$name.tar.gz" dir="$dest/$name" rc=0 latest
        tar -C / --sort=name --warning=no-file-changed --use-compress-program="gzip -n" \
          -cf "$new" "$@" || rc=$?
        # tar exits 1 when a file changed while being read; the copy is still usable.
        [ "$rc" -le 1 ]
        mkdir -p "$dir"
        # Not world-readable: MCP tokens, flood secret. filen reads them via ACL.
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
      archive mcp var/lib/mcp/state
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
