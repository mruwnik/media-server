{ config, inputs, lib, pkgs, ... }:

let
  # Unmodified channel builds, so they and their libraries (nginx's openssl)
  # come straight from cache.nixos.org and nothing that depends on the pin's
  # libraries is rebuilt. Only while the channel is ahead of nvmd's pin: a
  # forgotten nixpkgs-sec bump must not downgrade anything.
  secPkgs = inputs.nixpkgs-sec.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  channelAhead = inputs.nixpkgs-sec.lastModified > inputs.nixpkgs.lastModified;
  # For anything that builds on the Pi. Root's nix builds inside the calling
  # unit, not in nix-daemon, so both get them. 4G of RAM, half of it promised
  # again as zram: an evaluation takes 0.9G, one compiler on top up to 1.5G,
  # and the services need the rest. Above every service in the OOM order, so a
  # runaway build dies before mpd or rtorrent does.
  buildLimits = {
    MemoryHigh = "2G";
    MemoryMax = "2500M";
    MemorySwapMax = "1G";
    CPUWeight = 30;
    OOMScoreAdjust = 500;
  };

  # Exposed but left on the pin, because replacing them would compile here.
  # The heartbeat mails the ones the channel has moved past.
  watched = [ "openssl" "python3" "crowdsec" "radicale" "calibre-web" "curl" "glibc" "systemd" "samba" ];

  primaryUser = config.ahiru.primaryUser.name;
  nixosDir = "/home/${primaryUser}/nixos";
  notifyConfig = "/etc/update-notify-config";
  # Closure-aware analyzer: given the old and new flake.lock and a working
  # directory holding the updated flake, emits an email body to stdout.
  # First line is the subject (without the [ahiru] prefix).
  analyzeFlakeUpdate = pkgs.writers.writePython3Bin "analyze-flake-update" {
    flakeIgnore = [ "E501" "F541" "F841" "W503" "E731" ];
  } (builtins.readFile ./analyze_flake_update.py);
in
{
  services.nginx.package = lib.mkIf channelAhead secPkgs.nginx;
  programs.ssh.package = lib.mkIf channelAhead secPkgs.openssh;

  system.build.channelLag = lib.filterAttrs (_: v: lib.versionOlder v.pinned v.channel)
    (lib.genAttrs watched (name: { pinned = pkgs.${name}.version; channel = secPkgs.${name}.version; }));

  # ============================================================
  # Auto-Update Service - Pulls config changes and rebuilds
  # ============================================================
  # Configure recipient in /etc/update-notify-config:
  #   notify_email: "your@email.com"
  # Without it the deploy still runs; only the mails are skipped.

  # Daily timer to check for updates
  systemd.timers.nixos-update-check = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";  # Spread load
    };
  };

  # Keys allowed to sign what gets deployed (nixos-update-check, mcp-update).
  # A separate passphrase key kept out of ssh-agent, so agents can't sign deploys.
  environment.etc."git/allowed_signers".text = ''
    github@ahiru.pl ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBREefqiIvdKTXBxapCEo2wlyCvGoGfrDU5C325Gzj9Y deploy-sign@ahiru
  '';

  # Builds started by hand as a non-root user (nixos-rebuild build).
  systemd.services.nix-daemon.serviceConfig = buildLimits;

  systemd.services.nixos-update-check = {
    description = "Auto-update NixOS from git and notify via email";
    after = [ "network-online.target" ];
    # The heartbeat follows every run, whether or not the deploy worked.
    wants = [ "network-online.target" "flake-update-check.service" ];
    before = [ "flake-update-check.service" ];

    path = with pkgs; [ git nix coreutils gnugrep msmtp nixos-rebuild util-linux yq analyzeFlakeUpdate ];

    serviceConfig = {
      Type = "oneshot";
      User = "root";
      ExecStart = "${pkgs.bash}/bin/bash ${./nixos_deploy.sh}";
      # Normal runs take minutes. A cache miss that compiles here has hung the
      # Pi for 10h; the switch itself runs in its own unit and survives this.
      TimeoutStartSec = "3h";
      # mpd shares the real /tmp and could pre-create this job's files there.
      PrivateTmp = true;
      StateDirectory = "nixos-update-check";
    } // buildLimits // {
      # Losing a compiler to the cap fails the build; the script still has to
      # record that and send the mail.
      OOMPolicy = "continue";
    };

    # A switch that changes this unit would otherwise restart it halfway
    # through the deploy that is doing the switching.
    restartIfChanged = false;

    environment = {
      NIXOS_DIR = nixosDir;
      OWNER = primaryUser;
      ORIGIN_URL = "https://github.com/mruwnik/media-server.git";
      # Keys and verifier both come from the running system, never from the
      # repo: the fetched tree must not be able to vouch for itself.
      ALLOWED_SIGNERS = "/etc/git/allowed_signers";
      SSH_KEYGEN = "${pkgs.openssh}/bin/ssh-keygen";
      NOTIFY_CONFIG = notifyConfig;
    };
  };

  # ============================================================
  # Daily flake-update heartbeat with closure-aware analysis
  # ============================================================
  # Always sends one email per run. Subject classifies impact so
  # quiet days can be filtered by a mail rule if desired.
  #
  # It evaluates whatever the upstream flakes published last night, before
  # anyone has read or signed it. So: no import-from-derivation (evaluation
  # can't start builds), no route to loopback or the LAN, a memory cap, and a
  # read-only filesystem apart from the nix store and its own cache.
  systemd.services.flake-update-check = {
    description = "Mail what updating the flake inputs would change";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    path = with pkgs; [ git nix coreutils msmtp nixos-rebuild gnutar yq analyzeFlakeUpdate ];

    environment = {
      NIX_CONFIG = "allow-import-from-derivation = false";
      # /root is read-only here.
      XDG_CACHE_HOME = "/var/cache/flake-update-check";
    };

    serviceConfig = {
      Type = "oneshot";
      User = "root";
      TimeoutStartSec = "1h";
      # Evaluation peaks around 0.9G.
      MemoryHigh = "1500M";
      MemoryMax = "2G";
      MemorySwapMax = "512M";
      CPUWeight = 30;
      OOMScoreAdjust = 500;
      IPAddressDeny = [
        "127.0.0.0/8" "::1/128" "169.254.0.0/16" "fe80::/10"
        "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "fc00::/7"
      ];
      # nix resolves names itself rather than through nscd, and the box's own
      # resolver sits on the addresses denied above.
      BindReadOnlyPaths = [ "${pkgs.writeText "resolv.conf" "nameserver 9.9.9.9\nnameserver 1.1.1.1\n"}:/etc/resolv.conf" ];
      ProtectSystem = "strict";
      ReadWritePaths = [ "/nix" "-/var/log/msmtp.log" ];
      ProtectHome = "read-only";
      # Also where the work tree lives; systemd removes it when the run ends.
      PrivateTmp = true;
      NoNewPrivileges = true;
      CacheDirectory = "flake-update-check";
    };

    script = ''
      set -euo pipefail

      NOTIFY_EMAIL=$(yq -r '.notify_email // empty' ${notifyConfig} || true)
      if [ -z "$NOTIFY_EMAIL" ]; then
        echo "No notify_email in ${notifyConfig} - skipping"
        exit 0
      fi

      WORK=$(mktemp -d)
      LOCK_BEFORE=$(mktemp)
      LOG_FILE=$(mktemp)

      # Materialize the flake into a working dir so we never mutate
      # the live one. git archive captures tracked state; we then
      # overlay the live flake.lock (which may be ahead of HEAD).
      git -c safe.directory=${nixosDir} -C ${nixosDir} archive HEAD | tar -x -C "$WORK"
      cp ${nixosDir}/flake.lock "$WORK/flake.lock"
      cp "$WORK/flake.lock" "$LOCK_BEFORE"

      echo "Refreshing flake inputs in $WORK..."
      if (cd "$WORK" && nix flake update --refresh) 2>&1 | tee -a "$LOG_FILE"; then
        # stderr goes to the journal: the first line of stdout is the subject.
        BODY=$(analyze-flake-update "$LOCK_BEFORE" "$WORK/flake.lock" "$WORK" || echo "Analyzer failed; see service journal.")
        SUBJECT=$(printf '%s\n' "$BODY" | head -n1)
        REST=$(printf '%s\n' "$BODY" | tail -n +2)
        {
          echo "Subject: [ahiru] $SUBJECT"
          echo "To: $NOTIFY_EMAIL"
          echo "Content-Type: text/plain; charset=utf-8"
          echo ""
          echo "$REST"
          echo ""
          echo "---"
          echo "Sent from ahiru.pl update checker (heartbeat: always sends)"
        } | msmtp -t
      else
        {
          echo "Subject: [ahiru] Update checker: flake refresh FAILED"
          echo "To: $NOTIFY_EMAIL"
          echo "Content-Type: text/plain; charset=utf-8"
          echo ""
          echo "nix flake update --refresh failed. Last 50 log lines:"
          echo ""
          tail -50 "$LOG_FILE"
          echo ""
          echo "---"
          echo "Sent from ahiru.pl update checker"
        } | msmtp -t
      fi
    '';
  };
}
