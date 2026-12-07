{ config, lib, pkgs, ... }:

let
  primaryUser = config.ahiru.primaryUser.name;
  filenCli = "@filen/cli@0.0.39";
in
{
  # ============================================================
  # Backup - Filen CLI (native end-to-end encrypted cloud sync)
  # ============================================================
  # One-way upload of /media/data/backups to /backups on Filen. localBackup
  # never deletes cloud files, so wiping the local copy (it is NFS-writable
  # from the LAN) can't wipe the cloud one.
  # Credentials stored in /etc/filen-secrets (copy secrets/filen.yaml to Pi)

  environment.systemPackages = [ pkgs.nodejs_22 ];

  # Ensure directories exist (primaryUser owns backups and filen working dir)
  systemd.tmpfiles.rules = [
    "d /media/data/backups 0755 ${primaryUser} users -"
    "d /media/data/backups/ahiru-state 0700 ${primaryUser} users -"
    "d /media/data/.ahiru-state-staging 0700 root root -"
    "d /var/lib/filen 0700 ${primaryUser} users -"
  ];

  # Configure Filen at activation (runs as root, sets up for primaryUser)
  system.activationScripts.filen-setup = {
    text = ''
      SECRETS="/etc/filen-secrets"
      FILEN_DIR="/var/lib/filen"

      # Ensure filen directory exists with correct ownership
      mkdir -p "$FILEN_DIR"
      mkdir -p "$FILEN_DIR/.config"
      mkdir -p "$FILEN_DIR/filen-cli"
      chown -R ${primaryUser}:users "$FILEN_DIR"
      chmod 700 "$FILEN_DIR"

      if [ -f "$SECRETS" ]; then
        FILEN_USER=$(${pkgs.yq}/bin/yq -r '.filen_user' "$SECRETS")

        # Create sync pairs config - only backups, uploaded to /backups
        cat > "$FILEN_DIR/syncPairs.json" << EOF
[
  {
    "local": "/media/data/backups",
    "remote": "/backups",
    "syncMode": "localBackup",
    "alias": "backups"
  }
]
EOF
        chown ${primaryUser}:users "$FILEN_DIR/syncPairs.json"
        chmod 600 "$FILEN_DIR/syncPairs.json"
        echo "Filen configured for $FILEN_USER (running as ${primaryUser})"
      else
        echo "Warning: $SECRETS not found, Filen not configured"
      fi
    '';
  };

  # ============================================================
  # Filen sync service - runs all configured sync pairs
  # ============================================================
  systemd.services.filen-sync = {
    description = "Sync data with Filen cloud";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    path = [ pkgs.nodejs_22 pkgs.bash pkgs.coreutils pkgs.gnused pkgs.gnugrep ];

    serviceConfig = {
      Type = "oneshot";
      User = primaryUser;
      Group = "users";
      WorkingDirectory = "/var/lib/filen";
      ExecStart = pkgs.writeShellScript "filen-sync" ''
        set -euo pipefail

        export PATH="${pkgs.nodejs_22}/bin:$PATH"
        export HOME="/var/lib/filen"
        export FILEN_CLI_DATA_DIR="/var/lib/filen/filen-cli"
        FILEN="/var/lib/filen/node_modules/.bin/filen"

        # Install filen if needed
        if [ ! -x "$FILEN" ]; then
          echo "Installing Filen CLI..."
          cd /var/lib/filen
          ${pkgs.nodejs_22}/bin/npm install --save-exact ${filenCli}
        fi

        # Load credentials as environment variables (Filen CLI auth method)
        if [ -f /etc/filen-secrets ]; then
          export FILEN_EMAIL=$(${pkgs.yq}/bin/yq -r '.filen_user' /etc/filen-secrets)
          export FILEN_PASSWORD=$(${pkgs.yq}/bin/yq -r '.filen_password' /etc/filen-secrets)
        else
          echo "Error: /etc/filen-secrets not found"
          exit 1
        fi

        echo "Starting Filen sync as $FILEN_EMAIL..."
        $FILEN sync /var/lib/filen/syncPairs.json

        echo "Filen sync complete."
      '';
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  # Sync timer - every 15 minutes
  systemd.timers.filen-sync = {
    description = "Regular sync with Filen";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/15";  # Every 15 minutes
      Persistent = true;
    };
  };

  # ============================================================
  # Service state -> /media/data/backups/ahiru-state (then Filen)
  # ============================================================
  # Archives state that lives outside backups/ so filen-sync picks it up.
  # Whole tarballs under fixed names, not a mirror: localBackup never deletes
  # in the cloud, so a mirror's restore would resurrect deleted calendar
  # entries and stale loose git refs. Built outside the synced tree and
  # moved in, so a sync never uploads a half-written archive.
  # Copied live: an sqlite file caught mid-write can be torn. Left out as
  # re-creatable: acme certs, samba passdb, crowdsec, caches, /var/lib/nixos.
  systemd.services.ahiru-state-backup = {
    description = "Archive service state into the Filen backup tree";
    unitConfig.RequiresMountsFor = "/media/data";
    path = [ pkgs.gnutar pkgs.gzip ];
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
      # Unchanged sources give byte-identical archives (sorted, gzip -n), so
      # Filen's hash check skips the re-upload.
      archive() {
        local name="$1"; shift
        local rc=0
        tar -C / --sort=name --warning=no-file-changed --use-compress-program="gzip -n" \
          -cf "$stage/$name.tar.gz" "$@" || rc=$?
        # tar exits 1 when a file changed while being read; the copy is still usable.
        [ "$rc" -le 1 ]
        # dan-only: filen-sync runs as dan; these hold MCP tokens and the flood secret.
        chown ${primaryUser}:users "$stage/$name.tar.gz"
        chmod 0600 "$stage/$name.tar.gz"
        mv "$stage/$name.tar.gz" "$dest/$name.tar.gz"
      }
      archive git media/data/git
      archive calendar media/data/calendar
      archive mpd var/lib/mpd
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

  # ============================================================
  # Manual initialization service (run once to set up)
  # ============================================================
  systemd.services.filen-init = {
    description = "Initialize Filen sync (run once)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    path = [ pkgs.nodejs_22 pkgs.bash pkgs.coreutils pkgs.gnused pkgs.gnugrep ];

    serviceConfig = {
      Type = "oneshot";
      User = primaryUser;
      Group = "users";
      WorkingDirectory = "/var/lib/filen";
      ExecStart = pkgs.writeShellScript "filen-init" ''
        set -euo pipefail

        export PATH="${pkgs.nodejs_22}/bin:$PATH"
        export HOME="/var/lib/filen"
        export FILEN_CLI_DATA_DIR="/var/lib/filen/filen-cli"

        echo "Installing Filen CLI..."
        cd /var/lib/filen
        ${pkgs.nodejs_22}/bin/npm install --save-exact ${filenCli}

        FILEN="/var/lib/filen/node_modules/.bin/filen"

        # Load credentials as environment variables (Filen CLI auth method)
        if [ -f /etc/filen-secrets ]; then
          export FILEN_EMAIL=$(${pkgs.yq}/bin/yq -r '.filen_user' /etc/filen-secrets)
          export FILEN_PASSWORD=$(${pkgs.yq}/bin/yq -r '.filen_password' /etc/filen-secrets)
          echo "Authenticating as $FILEN_EMAIL..."
        else
          echo "Error: /etc/filen-secrets not found"
          exit 1
        fi

        # Create remote directory
        echo "Creating remote /backups directory..."
        $FILEN mkdir /backups 2>/dev/null || true

        # Run initial sync
        echo "Running initial sync..."
        $FILEN sync /var/lib/filen/syncPairs.json

        echo "Filen initialization complete."
      '';
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };
}
