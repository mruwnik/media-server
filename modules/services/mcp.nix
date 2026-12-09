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

  base = "/var/lib/mcp";
  repo = "${base}/repo";
  state = "${base}/state";
  # The venv is built on this interpreter, so it is in the system closure
  # (never garbage-collected under the venv) and follows nixpkgs updates.
  python = "${pkgs.python312}/bin/python3.12";

  migrate = pkgs.writeShellScript "mcp-migrate" (builtins.readFile ./mcp-migrate.sh);

  # Brings ${repo} to the signed tip of origin/master and its venv to
  # uv.lock. Runs as mcp-deploy; the server only ever reads the result.
  # Exits non-zero when anything was refused or failed, after doing what it
  # still could.
  deploy = pkgs.writeShellScript "mcp-deploy" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.git pkgs.uv pkgs.util-linux pkgs.coreutils ]}
    export HOME=${base}/.cache UV_CACHE_DIR=${base}/.cache/uv
    export UV_PYTHON_DOWNLOADS=never UV_NO_PROGRESS=1
    # mcp-setup and the mcp-update timer can overlap.
    exec 9>${base}/.cache/deploy.lock
    flock 9
    cd ${repo}
    rc=0

    # init + fetch, not clone: HEAD only ever names a commit that passed the
    # signature check below.
    if [ ! -d .git ]; then
      git init -q
      git remote add origin https://github.com/mruwnik/raspberry-mcp.git
    fi
    git fetch --no-tags origin || rc=1
    remote=$(git rev-parse -q --verify refs/remotes/origin/master)
    head=$(git rev-parse -q --verify HEAD || true)
    if [ "$head" = "$remote" ]; then
      :
    elif ! ${verifyCommit} "$remote"; then
      echo "REFUSED: $remote is not signed by a key in /etc/git/allowed_signers"
      rc=1
    elif [ -z "$head" ]; then
      git checkout --detach "$remote"
    # No rollback to an older signed commit via a force-push.
    elif ! git merge-base --is-ancestor HEAD "$remote"; then
      echo "REFUSED: $remote is not a descendant of $head"
      rc=1
    else
      git reset --hard "$remote"
    fi

    # Keyed on what the venv was built from, not on "the commit changed": a
    # sync that failed (PyPI down) is retried on the next run.
    want="$(git rev-parse --verify HEAD) ${python}"
    if [ "$(cat .venv/.deployed 2>/dev/null)" != "$want" ]; then
      # The server cannot write __pycache__, so compile here.
      uv sync --frozen --compile-bytecode --python ${python}
      .venv/bin/python -m compileall -q src
      echo "$want" > .venv/.deployed
      [ ! -d /run/mcp-update ] || touch /run/mcp-update/restart
      echo "deployed $want"
    fi
    # uv makes its lock 0666; the server could flock it and stall every sync.
    [ ! -e .venv/.lock ] || chmod 644 .venv/.lock
    exit $rc
  '';

  deployUnit = hardening // {
    Type = "oneshot";
    User = "mcp-deploy";
    Group = "mcp-deploy";
    # "-": mcp-setup's root ExecStartPre is what creates them.
    ReadWritePaths = [ "-${repo}" "-${base}/.cache" ];
    # A cold `uv sync` downloads and byte-compiles the whole venv.
    TimeoutStartSec = "20min";
  };

  serverEnvironment = {
    HOME = state;
    LOCAL_MCP_TOKEN_DB = "${state}/.token_db.json";
    LEARN_DB = "${state}/.learn.db";
    ANIME_BASE_PATH = "/media/data/Unsorted";
  };

  # The server's units: code is read-only (ProtectSystem=strict, and owned by
  # mcp-deploy anyway); it writes its state directory and the anime tree.
  serverUnit = hardening // {
    User = "mcp";
    Group = "mcp";
    StateDirectory = "mcp/state";
    StateDirectoryMode = "0700";
    WorkingDirectory = state;
    # Unsorted as a whole: anime_mark renames episodes from any series
    # directory into stalled/, and the history files are replaced by rename.
    ReadWritePaths = [ "/media/data/Unsorted" ];
  };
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

  users.users.mcp = {
    isSystemUser = true;
    group = "mcp";
    home = state;
    description = "Local MCP server user";
    # Not `users`: that is the group of everyone's personal files. Unsorted and
    # the torrent watch dir come from the ACL below.
    extraGroups = [ "htpasswd-readers" ];
  };
  users.groups.mcp = {};

  # Owns the checkout and the venv, so a compromised server cannot plant code
  # that survives a restart.
  users.users.mcp-deploy = {
    isSystemUser = true;
    group = "mcp-deploy";
    home = "${base}/.cache";
    description = "Deploys the MCP server's code";
  };
  users.groups.mcp-deploy = {};

  # Grant mcp user write access to Unsorted for anime downloads
  system.activationScripts.mcpAnimeAccess = lib.stringAfter [ "users" ] ''
    ${pkgs.acl}/bin/setfacl -m u:mcp:rwx /media/data/Unsorted 2>/dev/null || true
    ${pkgs.acl}/bin/setfacl -d -m u:mcp:rwx /media/data/Unsorted 2>/dev/null || true
  '';

  # Deploy on startup. mcp.service requires this, so it is stopped whenever
  # the layout migration or a venv rebuild runs.
  systemd.services.mcp-setup = {
    description = "Deploy the Local MCP server's code";
    wantedBy = [ "multi-user.target" ];
    before = [ "mcp.service" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    serviceConfig = deployUnit // {
      RemainAfterExit = true;
      ExecStartPre = "+${migrate} ${base} mcp mcp-deploy mcp.service";
    };
    # GitHub or PyPI being down must not keep an already deployed server from
    # starting; mcp-update keeps retrying and reports.
    script = "${deploy} || [ -x ${repo}/.venv/bin/local-mcp ]";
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
    # Requires: a setup that failed (no network at boot) is retried from here.
    requires = [ "mcp-setup.service" ];
    after = [ "network-online.target" "mcp-setup.service" "mcp.service" ];
    wants = [ "network-online.target" ];

    serviceConfig = deployUnit // {
      RuntimeDirectory = "mcp-update";
      ExecStart = deploy;
      # Root: mcp-deploy cannot manage units. Also starts a server that the
      # failed setup above left down.
      ExecStartPost = "+${pkgs.writeShellScript "mcp-restart" ''
        if [ -e /run/mcp-update/restart ]; then
          echo "Restarting MCP service..."
          exec ${pkgs.systemd}/bin/systemctl restart mcp.service
        fi
        exec ${pkgs.systemd}/bin/systemctl start mcp.service
      ''}";
    };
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

    environment = serverEnvironment;

    unitConfig.RequiresMountsFor = "/media/data";
    serviceConfig = serverUnit // {
      Type = "oneshot";
      ExecStart = "${repo}/.venv/bin/anime-check";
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

    environment = serverEnvironment // {
      LOCAL_MCP_PORT = "3001";
      LOCAL_MCP_BASE_URL = "https://ahiru.pl";
      LOCAL_MCP_HTPASSWD = "/etc/shared-htpasswd";
      MPD_HOST = "localhost";
      MPD_PORT = "6600";
    };

    serviceConfig = serverUnit // {
      Type = "simple";
      # The venv's own entry point, not `uv run`: that syncs the venv first,
      # which needs it writable.
      ExecStart = "${repo}/.venv/bin/local-mcp";
      Restart = "always";
      RestartSec = "10";
      # uvicorn waits for streaming MCP connections to drain, which never
      # happens on its own; cut the stop short instead of the 90s default.
      TimeoutStopSec = "15";
    };
  };
}
