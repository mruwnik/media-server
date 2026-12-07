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
  # nginx never serves a half-built or stale-file-carrying tree.
  buildSite = ''
    build_site() {
      local rev out
      rev=$(git -C "$BLOG_DIR" rev-parse HEAD)
      out="${siteDir}/$rev"
      rm -rf "$out"
      hugo --minify --source "$BLOG_DIR" --destination "$out"
      ln -sfn "$rev" "${siteDir}/current.new"
      mv -T "${siteDir}/current.new" "${siteDir}/current"
      find "${siteDir}" -mindepth 1 -maxdepth 1 ! -name "$rev" ! -name current -exec rm -rf {} +
    }
  '';

  # Shell function to apply theme patches (used by both services)
  applyThemePatches = ''
    apply_theme_patches() {
      local blog_dir="$1"
      echo "Applying theme patches..."
      # install, not cp: the store copies are 0444, which a non-root cp can't overwrite.
      for f in partials/head.html partials/footer.html posts/single.html notes/single.html; do
        install -D -m 0644 "/etc/ahiru-blog/theme-patches/$f" "$blog_dir/themes/cactus/layouts/$f"
      done
    }
  '';
in
{
  # ahiru.pl blog - auto-clone and build from git
  systemd.services.ahiru-blog = {
    description = "Clone and build ahiru.pl Hugo blog";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];

    path = [ pkgs.git pkgs.hugo pkgs.openssh ];
    environment = blogEnvironment;

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    } // blogServiceConfig;

    script = ''
      set -euo pipefail
      ${applyThemePatches}
      ${buildSite}

      BLOG_DIR="${blogDir}"

      # Clone or pull
      if [ ! -d "$BLOG_DIR/.git" ]; then
        echo "Cloning ahiru-blog..."
        find "$BLOG_DIR" -mindepth 1 -delete
        git clone --recurse-submodules ${blogRepo} "$BLOG_DIR"
      fi

      apply_theme_patches "$BLOG_DIR"

      build_site
      echo "Blog built successfully"
    '';
  };

  # Timer to rebuild blog every 5 minutes
  systemd.timers.ahiru-blog-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";  # Every 5 minutes
      Persistent = true;
    };
  };

  systemd.services.ahiru-blog-update = {
    description = "Update ahiru.pl blog";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    path = [ pkgs.git pkgs.hugo pkgs.openssh ];
    environment = blogEnvironment;

    serviceConfig = {
      Type = "oneshot";
    } // blogServiceConfig;

    script = ''
      set -euo pipefail
      ${applyThemePatches}
      ${buildSite}

      BLOG_DIR="${blogDir}"

      if [ -d "$BLOG_DIR/.git" ]; then
        cd "$BLOG_DIR"
        git config --unset core.sshCommand || true
        git remote set-url origin ${blogRepo}
        git fetch origin

        # Determine remote branch (main or master)
        if git show-ref --verify --quiet refs/remotes/origin/main; then
          REMOTE_BRANCH="origin/main"
        else
          REMOTE_BRANCH="origin/master"
        fi

        LOCAL=$(git rev-parse HEAD)
        REMOTE=$(git rev-parse "$REMOTE_BRANCH")

        if [ "$LOCAL" != "$REMOTE" ]; then
          echo "Updates found, rebuilding..."
          git reset --hard "$REMOTE_BRANCH"
          git submodule update --init --recursive

          apply_theme_patches "$BLOG_DIR"

          build_site
          echo "Blog updated"
        else
          echo "No updates"
        fi
      fi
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
