{ config, lib, pkgs, ... }:

let
  # ahiru-blog is private: a read-only deploy key (already on GitHub, generated
  # by hand in /var/lib/ahiru-blog/.ssh), used only for this repo.
  blogRepo = "git@github-ahiru-blog:mruwnik/ahiru-blog.git";
  blogDir = "/var/www/ahiru";
  # Built sites live in siteDir/<commit>; nginx serves siteDir/current.
  siteDir = "/var/www/ahiru-site";
  blogSshConfig = pkgs.writeText "blog-ssh-config" ''
    Host github-ahiru-blog
      HostName github.com
      User git
      IdentityFile /var/lib/ahiru-blog/.ssh/deploy_ed25519
      IdentitiesOnly yes
      StrictHostKeyChecking yes
      UserKnownHostsFile ${pkgs.writeText "github-known-hosts" "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n"}
  '';

  # git + hugo build whatever lands on GitHub every 5 min; confine them to
  # the checkout.
  blogServiceConfig = {
    User = "blog";
    Group = "blog";
    CacheDirectory = "blog";
    StateDirectory = "ahiru-blog";
    StateDirectoryMode = "0700";
    ReadWritePaths = [ blogDir siteDir ];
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
  blogEnvironment = {
    HOME = "/var/lib/ahiru-blog";
    HUGO_CACHEDIR = "/var/cache/blog/hugo";
  };

  # Builds into a fresh dir and swaps the `current` symlink with a rename, so
  # nginx never serves a half-built or stale-file-carrying tree. The dir name
  # includes the theme patches, so changing them rebuilds too.
  patchesId = builtins.substring 0 12 (builtins.hashString "sha256"
    (lib.concatMapStrings (f: builtins.readFile (../../static/theme-patches + "/${f}")) themePatches));
  themePatches = [ "partials/head.html" "partials/footer.html" "posts/single.html" "notes/single.html" ];
in
{
  # ahiru.pl blog: fetch (network, but not to this host or the LAN) and
  # build (no network) are separate units, so repo-controlled hugo config
  # can neither reach internal services nor exfiltrate. hugo's exec and
  # remote-fetch allowlists are pinned from the environment, which wins
  # over the repo's config; the theme needs neither (libsass is built in).
  systemd.services.ahiru-blog-fetch = {
    description = "Fetch the ahiru.pl blog repo";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.git pkgs.openssh ];
    environment = blogEnvironment;
    serviceConfig = blogServiceConfig // {
      Type = "oneshot";
      ReadWritePaths = [ blogDir ];
      # DNS goes through nscd's socket, so github.com still resolves.
      IPAddressDeny = [
        "127.0.0.0/8" "::1/128" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16"
        "169.254.0.0/16" "fe80::/10" "fc00::/7"
      ];
    };
    script = ''
      set -euo pipefail
      cd ${blogDir}
      if [ ! -d .git ]; then
        find . -mindepth 1 -delete
        git clone --recurse-submodules ${blogRepo} .
        exit 0
      fi
      git config --unset core.sshCommand || true
      git remote set-url origin ${blogRepo}
      git fetch --no-tags origin
      if git show-ref --verify --quiet refs/remotes/origin/main; then
        REMOTE=$(git rev-parse refs/remotes/origin/main)
      else
        REMOTE=$(git rev-parse refs/remotes/origin/master)
      fi
      if [ "$(git rev-parse HEAD)" != "$REMOTE" ]; then
        git reset --hard "$REMOTE"
        git submodule update --init --recursive
      fi
    '';
  };

  systemd.timers.ahiru-blog-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      Persistent = true;
    };
  };

  systemd.services.ahiru-blog-update = {
    description = "Build the ahiru.pl blog";
    # Also on boot/switch, so a new nginx root or patch set is built at once.
    wantedBy = [ "multi-user.target" ];
    requires = [ "ahiru-blog-fetch.service" ];
    after = [ "ahiru-blog-fetch.service" ];
    path = [ pkgs.git pkgs.hugo ];
    environment = blogEnvironment // {
      HUGO_SECURITY_EXEC_ALLOW = "none";
      HUGO_SECURITY_HTTP_URLS = "none";
    };
    serviceConfig = blogServiceConfig // {
      Type = "oneshot";
      PrivateNetwork = true;
    };
    script = ''
      set -euo pipefail
      cd ${blogDir}
      build="$(git rev-parse HEAD)-${patchesId}"
      [ "$(readlink ${siteDir}/current || true)" != "$build" ] || exit 0

      # install, not cp: the store copies are 0444, which a non-root cp can't overwrite.
      for f in ${lib.concatStringsSep " " themePatches}; do
        install -D -m 0644 "/etc/ahiru-blog/theme-patches/$f" "themes/cactus/layouts/$f"
      done

      rm -rf "${siteDir}/$build"
      hugo --minify --destination "${siteDir}/$build"
      ln -sfn "$build" ${siteDir}/current.new
      mv -T ${siteDir}/current.new ${siteDir}/current
      find ${siteDir} -mindepth 1 -maxdepth 1 ! -name "$build" ! -name current -exec rm -rf {} +
    '';
  };

  users.users.blog = {
    isSystemUser = true;
    group = "blog";
    description = "ahiru.pl blog builder";
    home = "/var/lib/ahiru-blog";
  };
  users.groups.blog = {};

  # The checkout used to be nginx-owned and built by root (nginx -> root via
  # git hooks/config). Re-own it once.
  system.activationScripts.blogOwnership = lib.stringAfter [ "users" ] ''
    mkdir -p ${blogDir}
    [ "$(stat -c %U ${blogDir})" = blog ] || chown -R -h blog:blog ${blogDir}
    # The deploy key was created root-owned by hand.
    [ ! -d /var/lib/ahiru-blog ] || chown -R -h blog:blog /var/lib/ahiru-blog
    # nginx serves ${siteDir}/current from this switch on, before the first
    # build: seed it with the last in-place build so there's no 404 window.
    if [ ! -e ${siteDir}/current ] && [ -d ${blogDir}/public ]; then
      mkdir -p ${siteDir}
      cp -a ${blogDir}/public ${siteDir}/seed
      ln -sfn seed ${siteDir}/current
      chown -R -h blog:blog ${siteDir}
    fi
  '';

  # Theme patches for Hugo compatibility (deprecated analytics removed, custom layouts)
  environment.etc."ahiru-blog/theme-patches/partials/head.html".source = ../../static/theme-patches/partials/head.html;
  environment.etc."ahiru-blog/theme-patches/partials/footer.html".source = ../../static/theme-patches/partials/footer.html;
  environment.etc."ahiru-blog/theme-patches/posts/single.html".source = ../../static/theme-patches/posts/single.html;
  environment.etc."ahiru-blog/theme-patches/notes/single.html".source = ../../static/theme-patches/notes/single.html;

  # media.ahiru.pl - copy static files from this repo
  environment.etc."www/media/index.html" = {
    source = ../../static/media-index.html;
    mode = "0644";
  };
  environment.etc."www/media/learn.html" = {
    source = ../../static/media-learn.html;
    mode = "0644";
  };
  environment.etc."www/media/img/bus.jpg" = {
    source = ../../static/media-img/bus.jpg;
    mode = "0644";
  };

  # Ensure media directory exists and copy index.html there
  systemd.services.media-portal-setup = {
    description = "Set up media.ahiru.pl portal";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    # The script only names /etc paths, so it wouldn't re-run when the files change
    restartTriggers = map (f: config.environment.etc."www/media/${f}".source) [ "index.html" "learn.html" "img/bus.jpg" ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };

    script = ''
      mkdir -p /var/www/media/img
      cp /etc/www/media/index.html /var/www/media/index.html
      cp /etc/www/media/learn.html /var/www/media/learn.html
      cp /etc/www/media/img/bus.jpg /var/www/media/img/bus.jpg
      chown -R nginx:nginx /var/www/media
    '';
  };

  # Ensure directories exist
  systemd.tmpfiles.rules = [
    "d /var/lib/ahiru-blog/.ssh 0700 blog blog -"
    "L+ /var/lib/ahiru-blog/.ssh/config - - - - ${blogSshConfig}"
    "d /var/www 0755 nginx nginx -"
    "d ${siteDir} 0755 blog blog -"
    "d /var/www/media 0755 nginx nginx -"
  ];
}
