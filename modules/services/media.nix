{ config, lib, pkgs, ... }:

let
  primaryUser = config.ahiru.primaryUser.name;
  bookLibrary = "/media/data/Books";

  # calibre-web edits metadata, regenerates covers and takes uploads;
  # ${primaryUser} curates by hand and must reach what calibre created. The
  # rest of `users`, the owning group, only reads.
  libraryAcl = perms: "u:calibre:${perms}w,u:${primaryUser}:${perms}w,g::${perms}";
  dirAcl = libraryAcl "rx";
  defaultAcl = lib.concatMapStringsSep "," (e: "d:${e}") (lib.splitString "," "${dirAcl},o::rx");

  # What calibre creates inherits the default ACL; the stamp pass covers books
  # moved in. The stamp is named after the ACL, so changing it redoes the tree.
  calibreAcl = pkgs.writeShellScript "calibre-library-acl" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.acl pkgs.findutils pkgs.coreutils pkgs.util-linux ]}
    mountpoint -q /media/data && [ -d ${bookLibrary} ] || exit 0
    mkdir -p /var/lib/calibre-web
    stamp=/var/lib/calibre-web/.acl-stamp-${builtins.substring 0 8 (builtins.hashString "sha256" defaultAcl)}
    newer=()
    [ -e "$stamp" ] && newer=(-cnewer "$stamp")
    # -b/-k: the tree carried g:users:rwx and stray entries for rumun,
    # torrents and mcp; whatever else is on a file goes. o-w: some of it was
    # world-writable.
    find ${bookLibrary} -type f "''${newer[@]}" -exec setfacl -b -m ${libraryAcl "r"} {} +
    find ${bookLibrary} -type d "''${newer[@]}" -exec setfacl -b -k -m ${dirAcl},${defaultAcl} {} +
    find ${bookLibrary} \( -type d -o -type f \) "''${newer[@]}" -perm /o+w -exec chmod o-w {} +
    # After, not before: setfacl itself bumps ctime.
    touch "$stamp"
  '';
in
{
  # MPD HTTP stream: LAN only, it has no auth.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -s 192.168.0.0/24 -p tcp --dport 8030 -j nixos-fw-accept

    # calibre-web takes X-Remote-User on trust, so of the local users only
    # nginx may reach it, plus the health check (root, or ${primaryUser} by hand).
    iptables -D OUTPUT -o lo -p tcp --dport 8083 --syn -j calibre-web 2>/dev/null || true
    iptables -F calibre-web 2>/dev/null || iptables -N calibre-web
    for u in nginx root ${primaryUser}; do
      iptables -A calibre-web -m owner --uid-owner "$u" -j RETURN
    done
    iptables -A calibre-web -j REJECT
    # Only the SYN: later packets can outlive the socket the owner match needs.
    iptables -A OUTPUT -o lo -p tcp --dport 8083 --syn -j calibre-web
  '';

  networking.firewall.extraStopCommands = ''
    iptables -D OUTPUT -o lo -p tcp --dport 8083 --syn -j calibre-web 2>/dev/null || true
  '';

  # ============================================================
  # Calibre-web - Ebook library web interface
  # ============================================================
  services.calibre-web = {
    enable = true;
    user = "calibre";
    group = "calibre";
    listen = {
      ip = "127.0.0.1";
      port = 8083;
    };
    options = {
      calibreLibrary = bookLibrary;
      enableBookUploading = true;
      reverseProxyAuth = {
        enable = true;
        header = "X-Remote-User";
      };
    };
  };

  # Sandbox the (publicly proxied) calibre-web service. The nixpkgs module sets
  # none of this. StateDirectory=calibre-web keeps app.db writable under
  # ProtectSystem=strict; the library needs an explicit grant. No
  # MemoryDenyWriteExecute — Python/cffi needs W+X pages.
  systemd.services.calibre-web = {
    unitConfig.RequiresMountsFor = bookLibrary;
    serviceConfig = {
      # ExecStartPre overruns the 90s default when a switch loads the Pi.
      TimeoutStartSec = "5min";
      ExecStartPre = [ "+${calibreAcl}" ];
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
      ReadWritePaths = [ bookLibrary ];
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
    };
  };

  # Not in `users`, the group of everyone's personal files: the library is
  # granted by ACL, whose mask the 0775 tmpfiles rule in storage.nix keeps rwx.
  users.users.calibre = {
    isSystemUser = true;
    group = "calibre";
    home = bookLibrary;
    description = "Calibre-web service user";
  };
  users.groups.calibre = {};

  system.activationScripts.calibreLibraryAcl = lib.stringAfter [ "users" ] "${calibreAcl}";

  # ============================================================
  # MPD - Music Player Daemon
  # ============================================================
  services.mpd = {
    enable = true;
    user = "mpd";

    settings = {
      music_directory = "/media/data/Music";
      playlist_directory = "/var/lib/mpd/playlists";
      # Explicit: the 26.05 default is ${dataDir}/tag_cache, which would orphan
      # the existing db and force a full rescan of the library.
      db_file = "/var/lib/mpd/mpd.db";

      # Only local connections for control
      bind_to_address = "localhost";

      audio_output = [
        # Hardware audio output (3.5mm headphone jack)
        {
          type = "alsa";
          name = "Headphones";
          device = "hw:CARD=Headphones,DEV=0";
          mixer_type = "software";
        }
        # HTTP streaming output (replaces Icecast)
        {
          type = "httpd";
          name = "HTTP Stream";
          encoder = "lame";
          port = 8030;
          bitrate = 192;
          format = "44100:16:2";
          always_on = "yes";
          tags = "yes";
        }
        # Null output for when no listeners (prevents MPD from pausing)
        {
          type = "null";
          name = "Null Output";
        }
      ];
    };
  };

  # MPD user needs access to Music directory
  users.users.mpd.extraGroups = [ "audio" ];

  # Boot I/O (load ~12) once pushed startup past the 90s default; a manual restart takes ~4s.
  systemd.services.mpd.serviceConfig = {
    TimeoutStartSec = "5min";
    Restart = "on-failure";
    RestartSec = "30s";
  };

  # ============================================================
  # myMPD - Modern web UI for MPD
  # ============================================================
  services.mympd = {
    enable = true;
    settings = {
      http_port = 8080;
      http_host = "127.0.0.1";
      mympd_uri = "/music";
    };
  };

  # Daily music library rescan (like old cron job)
  systemd.services.mpd-rescan = {
    description = "Rescan MPD music library";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.mpc}/bin/mpc update --wait";
      User = "mpd";
    };
  };

  systemd.timers.mpd-rescan = {
    description = "Daily MPD library rescan";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
    };
  };

  environment.systemPackages = with pkgs; [
    mpc     # MPD command-line client
    alsa-utils  # aplay, amixer, etc.
    sqlite      # For calibre-web user sync
  ];

  # Sync htpasswd users to calibre-web before it starts
  systemd.services.calibre-web-user-sync = {
    description = "Sync htpasswd users to Calibre-Web";
    before = [ "calibre-web.service" ];
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];

    path = [ pkgs.sqlite ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };

    script = ''
      DB="/var/lib/calibre-web/app.db"

      # Wait for database to exist (created by calibre-web on first run)
      if [ ! -f "$DB" ]; then
        echo "Calibre-web database not found yet, skipping user sync"
        exit 0
      fi

      # Create users with appropriate roles. `role` is a calibre-web permission
      # bitmask: ADMIN=1, DOWNLOAD=2, UPLOAD=4, EDIT=8, PASSWD=16, ANON=32,
      # EDIT_SHELVES=64, DELETE=128, VIEWER=256. 479 = the full admin set (all
      # but ANON) — needed to UPLOAD/download/edit from the web UI; admin(1)
      # alone only unlocks the settings panel. role=0 = browse only (no download).
      create_user() {
        local user=$1
        local role=$2
        EXISTS=$(sqlite3 "$DB" "SELECT COUNT(*) FROM user WHERE name='$user';")
        if [ "$EXISTS" -eq 0 ]; then
          echo "Creating calibre-web user: $user (role=$role)"
          # NB: default_language is calibre-web's *book-content* language filter
          # (User.filter_language() returns it), NOT the UI language. It must be
          # 'all' or the user sees only books whose language matches exactly.
          # The library uses ISO 639-2 codes ('eng', 'pol', ...), so 'en' matched
          # zero books and the library appeared empty. locale ('en') is the UI lang.
          sqlite3 "$DB" "INSERT INTO user (name, email, password, role, sidebar_view, default_language, locale, view_settings) VALUES ('$user', '$user@local', '''''', $role, 4095, 'all', 'en', '${"{}"}');"
        else
          echo "User $user already exists"
        fi
      }

      create_user "${primaryUser}" 479    # full admin (incl. upload/download/edit)
      create_user "nadia" 0    # reader
      create_user "rumun" 0    # reader
    '';
  };
}
