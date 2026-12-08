{ config, lib, pkgs, ... }:

let
  # Systemd sandbox for the mcp units. No MemoryDenyWriteExecute: the venv
  # pulls in cffi-based wheels (bcrypt, cryptography) whose libffi closures
  # need writable+executable pages. AF_NETLINK stays allowed — getifaddrs()
  # uses it and returns EPERM (not an ignorable error) when filtered.
  hardening = {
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
  };
  # Allowed keys come from the running system (updates.nix), never the repo.
  verifyCommit = "git -c gpg.ssh.allowedSignersFile=/etc/git/allowed_signers -c gpg.ssh.program=${pkgs.openssh}/bin/ssh-keygen verify-commit";
in
{
  # ============================================================
  # Local MCP Server - Music/MPD control and anime management
  # https://github.com/mruwnik/raspberry-mcp
  # ============================================================

  # System packages needed
  environment.systemPackages = with pkgs; [
    git
    python312
    uv
  ];

  # MCP service user
  users.users.mcp = {
    isSystemUser = true;
    group = "mcp";
    home = "/var/lib/mcp";
    description = "Local MCP server user";
    # Not `users`: that is the group of everyone's personal files. Unsorted and
    # the torrent watch dir come from the ACL below.
    extraGroups = [ "htpasswd-readers" ];
  };
  users.groups.mcp = {};

  # Ensure directories exist
  systemd.tmpfiles.rules = [
    "d /var/lib/mcp 0750 mcp mcp -"
    "d /var/lib/mcp/repo 0750 mcp mcp -"
  ];

  # Grant mcp user write access to Unsorted for anime downloads
  system.activationScripts.mcpAnimeAccess = lib.stringAfter [ "users" ] ''
    ${pkgs.acl}/bin/setfacl -m u:mcp:rwx /media/data/Unsorted 2>/dev/null || true
    ${pkgs.acl}/bin/setfacl -d -m u:mcp:rwx /media/data/Unsorted 2>/dev/null || true
  '';

  # Clone/update repo on startup
  systemd.services.mcp-setup = {
    description = "Setup Local MCP repository";
    wantedBy = [ "multi-user.target" ];
    before = [ "mcp.service" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    path = [ pkgs.git pkgs.openssh ];

    serviceConfig = {
      Type = "oneshot";
      User = "mcp";
      Group = "mcp";
      WorkingDirectory = "/var/lib/mcp";
      RemainAfterExit = true;
    } // hardening // {
      ReadWritePaths = [ "/var/lib/mcp" ];
    };

    script = ''
      set -euo pipefail
      if [ ! -d /var/lib/mcp/repo/.git ]; then
        echo "Cloning raspberry-mcp repository..."
        git clone --no-checkout --no-tags https://github.com/mruwnik/raspberry-mcp.git /var/lib/mcp/repo
        cd /var/lib/mcp/repo
        REMOTE=$(git rev-parse refs/remotes/origin/master)
        if ! ${verifyCommit} "$REMOTE"; then
          echo "REFUSED: $REMOTE is not signed by a key in /etc/git/allowed_signers"
          exit 1
        fi
        git checkout --detach "$REMOTE"
      else
        echo "Updating raspberry-mcp repository..."
        cd /var/lib/mcp/repo
        git fetch --no-tags origin
        REMOTE=$(git rev-parse refs/remotes/origin/master)
        # Unsigned or not a fast-forward (an old signed commit replayed):
        # keep running the current checkout; mcp-update alerts.
        if ${verifyCommit} "$REMOTE" && git merge-base --is-ancestor HEAD "$REMOTE"; then
          git reset --hard "$REMOTE"
        else
          echo "not deploying $REMOTE: unsigned, or not a descendant of $(git rev-parse HEAD)"
        fi
      fi
    '';
  };

  # Timer to check for MCP updates every 5 minutes
  systemd.timers.mcp-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";  # Every 5 minutes
      Persistent = true;
    };
  };

  systemd.services.mcp-update = {
    description = "Check for MCP server updates";
    after = [ "network-online.target" "mcp.service" ];
    wants = [ "network-online.target" ];

    path = [ pkgs.git pkgs.util-linux ];

    serviceConfig = {
      Type = "oneshot";
    };

    script = ''
      set -euo pipefail
      REPO_DIR="/var/lib/mcp/repo"
      if [ -d "$REPO_DIR/.git" ]; then
        cd "$REPO_DIR"
        # Run git commands as mcp user (owns the repo)
        runuser -u mcp -- git fetch --no-tags origin
        LOCAL=$(runuser -u mcp -- git rev-parse HEAD)
        REMOTE=$(runuser -u mcp -- git rev-parse refs/remotes/origin/master)

        if [ "$LOCAL" != "$REMOTE" ]; then
          if ! runuser -u mcp -- ${verifyCommit} "$REMOTE"; then
            echo "REFUSED: $REMOTE is not signed by a key in /etc/git/allowed_signers"
            exit 1
          fi
          # No rollback to an older signed commit via a force-push.
          if ! runuser -u mcp -- git merge-base --is-ancestor HEAD "$REMOTE"; then
            echo "REFUSED: $REMOTE is not a descendant of $LOCAL"
            exit 1
          fi
          echo "Updates found, updating..."
          runuser -u mcp -- git reset --hard "$REMOTE"
          echo "Restarting MCP service..."
          systemctl restart mcp.service
        else
          echo "No updates"
        fi
      fi
    '';
  };

  # Timer to check for new anime every 4 hours
  systemd.timers.anime-check = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 0/4:00:00";  # Every 4 hours
      Persistent = true;
    };
  };

  systemd.services.anime-check = {
    description = "Check for new anime episodes";
    after = [ "network-online.target" "mcp-setup.service" ];
    wants = [ "network-online.target" ];

    path = [ pkgs.python312 pkgs.uv pkgs.git ];

    environment = {
      HOME = "/var/lib/mcp";
      ANIME_BASE_PATH = "/media/data/Unsorted";
    };

    unitConfig.RequiresMountsFor = "/media/data";
    serviceConfig = {
      Type = "oneshot";
      User = "mcp";
      Group = "mcp";
      WorkingDirectory = "/var/lib/mcp/repo";
      ExecStart = "${pkgs.uv}/bin/uv run anime-check";
    } // hardening // {
      ReadWritePaths = [ "/var/lib/mcp" "/media/data/Unsorted" ];
    };
  };

  # Main MCP service
  systemd.services.mcp = {
    description = "Local MCP Server";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" "mcp-setup.service" "mpd.service" ];
    requires = [ "mcp-setup.service" ];
    unitConfig.RequiresMountsFor = "/media/data";
    # A running process keeps the groups it started with.
    restartTriggers = [ (toString config.users.users.mcp.extraGroups) ];

    path = [ pkgs.python312 pkgs.uv pkgs.git ];

    environment = {
      HOME = "/var/lib/mcp";
      LOCAL_MCP_PORT = "3001";
      LOCAL_MCP_BASE_URL = "https://ahiru.pl";
      LOCAL_MCP_HTPASSWD = "/etc/shared-htpasswd";
      MPD_HOST = "localhost";
      MPD_PORT = "6600";
      ANIME_BASE_PATH = "/media/data/Unsorted";
    };

    serviceConfig = {
      Type = "simple";
      User = "mcp";
      Group = "mcp";
      WorkingDirectory = "/var/lib/mcp/repo";
      ExecStart = "${pkgs.uv}/bin/uv run local-mcp";
      Restart = "always";
      RestartSec = "10";
      # uvicorn waits for streaming MCP connections to drain, which never
      # happens on its own; cut the stop short instead of the 90s default.
      TimeoutStopSec = "15";
    } // hardening // {
      # /var/lib/mcp: repo checkout + uv venv/cache (HOME). Unsorted: anime
      # downloads + rtorrent .watch drops. htpasswd + MPD are read/socket only.
      ReadWritePaths = [ "/var/lib/mcp" "/media/data/Unsorted" ];
    };
  };
}
