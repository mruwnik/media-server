{ config, lib, pkgs, ... }:

let
  user = config.ahiru.primaryUser.name;
  mirrors = "/media/data/git-mirrors";
  bundles = "/media/data/backups/dan/repos/github";
  keys = "/var/lib/github-mirror/keys";

  repos = [
    "memory"
    "raspberry-mcp"
    "media-server"
    "differ"
    "vr-apps"
    "minecraft-agents"
    "claude-config"
    "chicken-master"
    "invoices"
    "checker"
    "bomber"
    "garden"
    "leaflets"
    "magnolia"
    "mruwnik.github.io"
    "questions"
    "reciept"
    "tree-lisp"
  ];

  # Fetched over ssh with ${keys}/<repo>_ed25519, a read-only deploy key.
  privateRepos = [ "ahiru-blog" ];

  # Pinned so a spoofed github.com can't be trusted on first use.
  knownHosts = pkgs.writeText "github-known-hosts"
    "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n";

  github-mirror = pkgs.writers.writePython3Bin "github-mirror" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./github_mirror.py);
in
{
  # Bare mirrors stay out of backups/: they are rewritten on every fetch, and
  # Filen only uploads new files. The append-only bundle trail goes there instead.
  systemd.tmpfiles.rules = [
    "d ${mirrors} 0700 ${user} users -"
    "d /var/lib/github-mirror 0700 ${user} users -"
    "d ${keys} 0700 ${user} users -"
  ];

  # Not tmpfiles: it refuses the dan -> root -> dan ownership path to repos/.
  # 0750, not 0700: on an ACL'd dir the group bits are the mask the uploader
  # reads through. backup.nix's ACL is what keeps group and other out.
  system.activationScripts.githubMirrorBundles = lib.stringAfter [ "users" "filenBackupAcl" ] ''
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
    path = [ pkgs.git pkgs.openssh ];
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
      ExecStart = "${github-mirror}/bin/github-mirror --user mruwnik --mirrors ${mirrors} --bundles ${bundles} --keys ${keys} --known-hosts ${knownHosts} ${lib.concatMapStringsSep " " (r: "--private ${r}") privateRepos} ${toString repos}";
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
