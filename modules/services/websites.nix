{ config, lib, pkgs, ... }:

let
  blogRepo = "https://github.com/mruwnik/ahiru-blog.git";

  # Shell function to apply theme patches (used by both services)
  applyThemePatches = ''
    apply_theme_patches() {
      local blog_dir="$1"
      echo "Applying theme patches..."
      cp /etc/ahiru-blog/theme-patches/partials/head.html "$blog_dir/themes/cactus/layouts/partials/head.html"
      cp /etc/ahiru-blog/theme-patches/partials/footer.html "$blog_dir/themes/cactus/layouts/partials/footer.html"
      cp /etc/ahiru-blog/theme-patches/posts/single.html "$blog_dir/themes/cactus/layouts/posts/single.html"
      mkdir -p "$blog_dir/themes/cactus/layouts/notes"
      cp /etc/ahiru-blog/theme-patches/notes/single.html "$blog_dir/themes/cactus/layouts/notes/single.html"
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

    path = [ pkgs.git pkgs.hugo ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "root";
      Group = "root";
    };

    script = ''
      set -euo pipefail
      ${applyThemePatches}

      BLOG_DIR="/var/www/ahiru"

      # Clone or pull
      if [ ! -d "$BLOG_DIR/.git" ]; then
        echo "Cloning ahiru-blog..."
        rm -rf "$BLOG_DIR"
        git clone --recurse-submodules ${blogRepo} "$BLOG_DIR"
      fi

      apply_theme_patches "$BLOG_DIR"

      # Build with Hugo (in-place)
      cd "$BLOG_DIR"
      hugo --minify

      # Set permissions for nginx
      chown -R nginx:nginx "$BLOG_DIR"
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

    path = [ pkgs.git pkgs.hugo ];

    serviceConfig = {
      Type = "oneshot";
      User = "root";
      Group = "root";
    };

    script = ''
      set -euo pipefail
      ${applyThemePatches}

      BLOG_DIR="/var/www/ahiru"

      if [ -d "$BLOG_DIR/.git" ]; then
        cd "$BLOG_DIR"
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

          hugo --minify
          chown -R nginx:nginx "$BLOG_DIR"
          echo "Blog updated"
        else
          echo "No updates"
        fi
      fi
    '';
  };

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
    "d /var/www 0755 nginx nginx -"
    "d /var/www/media 0755 nginx nginx -"
  ];
}
