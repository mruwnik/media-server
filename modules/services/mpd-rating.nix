{ config, pkgs, ... }:

# Durable, portable song ratings for MPD.
#
# Ratings are written into the file's own tags (FMPS_RATING / POPM) -- the
# source of truth that survives player and database changes -- and mirrored
# into an MPD `rating` sticker (0-10) so myMPD and the MCP server can show and
# set them without filesystem access. An hourly reaper syncs stickers into
# tags and bins (recoverably) tracks rated 1 star.
#
# File-touching work runs as the primary user, who owns /media/data/Music; the
# MCP server (user `mcp`) can only set stickers, which the reaper then persists.

let
  user = config.ahiru.primaryUser.name;
  music = config.services.mpd.settings.music_directory;
  bin = "${music}.bin";

  # The rating engine. Talks to MPD over its socket and tags files with
  # mutagen; needs no external binaries.
  mpd-rating = pkgs.writers.writePython3Bin "mpd-rating" {
    libraries = [ pkgs.python3Packages.mutagen ];
    flakeIgnore = [ "E501" "F541" "F841" "W503" "E731" "E203" ];
  } (builtins.readFile ./mpd_rating.py);

  # `mpdrate N [uri]` — rate the current (or given) track.
  mpdrate = pkgs.writeShellScriptBin "mpdrate" ''
    exec ${mpd-rating}/bin/mpd-rating rate "$@"
  '';

  # `mpdbin` — binning *is* one-starring; thin wrapper around the rater.
  mpdbin = pkgs.writeShellScriptBin "mpdbin" ''
    case "''${1:-}" in
      --list)    exec ${mpd-rating}/bin/mpd-rating list ;;
      --restore) shift; exec ${mpd-rating}/bin/mpd-rating restore "$@" ;;
      "")        exec ${mpd-rating}/bin/mpd-rating rate 1 ;;
      *) echo "usage: mpdbin [--list | --restore [query]]   (no args = bin current track)" >&2
         exit 2 ;;
    esac
  '';
in
{
  environment.systemPackages = [ mpd-rating mpdrate mpdbin ];

  systemd.tmpfiles.rules = [ "d ${bin} 0755 ${user} users -" ];

  # Hourly: persist any stickers (e.g. set via myMPD) into file tags, then bin
  # what is rated 1 star. Runs as the file owner so it can move files.
  #
  # Its input is whatever any local process told MPD (no password on :6600),
  # and ${user} is root-equivalent through sudo. So it may only write the
  # library and the bin, cannot gain privileges, and bins a capped number of
  # tracks a run. Over the cap it exits non-zero, which the health check
  # mails as a failed unit; the journal has the count.
  systemd.services.mpd-reaper = {
    description = "Sync MPD ratings to file tags and bin 1-star tracks";
    after = [ "mpd.service" ];
    unitConfig.RequiresMountsFor = "/media/data";
    serviceConfig = {
      Type = "oneshot";
      User = user;
      ExecStart = "${mpd-rating}/bin/mpd-rating reap";
      TimeoutStartSec = "30min";

      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ music bin ];
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      CapabilityBoundingSet = "";
      # MPD on loopback is the only peer.
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" "~@resources" ];
      UMask = "0022";
    };
  };

  systemd.timers.mpd-reaper = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };
}
