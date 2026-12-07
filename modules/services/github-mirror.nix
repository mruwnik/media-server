{ config, lib, pkgs, ... }:

let
  user = config.ahiru.primaryUser.name;
  mirrors = "/media/data/git-mirrors";
  bundles = "/media/data/backups/dan/repos/github";
  tokenFile = "/etc/github-mirror-token";

  # PLACEHOLDER: the old backups/dan/repos snapshot's repos that are still
  # public. Dan to pick the real set. Private ones (e.g. ahiru-blog) need
  # ${tokenFile}: a read-only fine-grained PAT, owned by ${user}, mode 0400.
  repos = [
    "bomber"
    "chicken-master"
    "garden"
    "invoices"
    "leaflets"
    "magnolia"
    "mruwnik.github.io"
    "questions"
    "raspberry-mcp"
    "reciept"
    "tree-lisp"
  ];

  github-mirror = pkgs.writers.writePython3Bin "github-mirror" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./github_mirror.py);
in
{
  # Bare mirrors stay out of backups/: they are rewritten on every fetch, and
  # Filen only uploads new files. The append-only bundle trail goes there instead.
  systemd.tmpfiles.rules = [ "d ${mirrors} 0750 ${user} users -" ];

  # Not tmpfiles: it refuses the dan -> root -> dan ownership path to repos/
  system.activationScripts.githubMirrorBundles = lib.stringAfter [ "users" ] ''
    install -d -o ${user} -g users -m 0750 ${bundles}
  '';

  systemd.timers.github-mirror = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  # Failure alerts come from the hourly health-check's "no failed units" check.
  systemd.services.github-mirror = {
    description = "Mirror GitHub repos and add bundles of new history to the backup tree";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = "/media/data";
    path = [ pkgs.git ];
    environment = {
      # Dan's own git config (url rewrites, credential helpers) must not apply.
      GIT_CONFIG_GLOBAL = "/dev/null";
      GIT_CONFIG_NOSYSTEM = "1";
      GIT_TERMINAL_PROMPT = "0";
    };
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = "users";
      ExecStart = "${github-mirror}/bin/github-mirror --user mruwnik --mirrors ${mirrors} --bundles ${bundles} --token-file ${tokenFile} ${toString repos}";
      TimeoutStartSec = "6h";
      Nice = 19;
      IOSchedulingClass = "idle";
      ProtectSystem = "strict";
      ReadWritePaths = [ mirrors bundles ];
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      LockPersonality = true;
      RestrictNamespaces = true;
      SystemCallFilter = [ "@system-service" ];
    };
  };
}
