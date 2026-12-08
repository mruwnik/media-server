{ config, lib, pkgs, ... }:

{
  # rtorrent config uses 'sh' without full path - NixOS needs this symlink
  system.activationScripts.binsh = lib.stringAfter [ "stdio" ] ''
    mkdir -p /bin
    ln -sfn ${pkgs.bash}/bin/bash /bin/sh
  '';

  # Open port for incoming peer connections
  networking.firewall.allowedTCPPorts = [ 50000 ];
  networking.firewall.allowedUDPPorts = [ 50000 ];

  # Backstop for the peer caps below: the ISP's anti-DDoS blocks us on SYN floods.
  networking.firewall.extraCommands = ''
    ip46tables -D OUTPUT -j torrents-syn 2>/dev/null || true
    ip46tables -F torrents-syn 2>/dev/null || ip46tables -N torrents-syn
    ip46tables -A torrents-syn -o lo -j RETURN
    ip46tables -A torrents-syn -m owner ! --uid-owner torrents -j RETURN
    ip46tables -A torrents-syn -p tcp --syn -m conntrack --ctstate NEW \
      -m limit --limit 20/s --limit-burst 40 -j RETURN
    ip46tables -A torrents-syn -p tcp --syn -m conntrack --ctstate NEW -j DROP
    ip46tables -A OUTPUT -j torrents-syn

    # libtorrent's DHT ignores ipv4_filter and adds LAN hosts that query it
    # (directly or hairpinned via the router) to its routing table, then pings them.
    iptables -I nixos-fw -s 192.168.0.0/16 -p udp --dport ${toString config.services.rtorrent.port} -j DROP
  '';
  networking.firewall.extraStopCommands = ''
    ip46tables -D OUTPUT -j torrents-syn 2>/dev/null || true
  '';

  # ============================================================
  # rtorrent - BitTorrent client
  # ============================================================
  services.rtorrent = {
    enable = true;
    user = "torrents";
    group = "torrents";
    dataDir = "/media/data/Unsorted";
    downloadDir = "/media/data/Unsorted/.downloading";
    port = 50000;
    openFirewall = false;  # We handle firewall above

    # Only add settings not provided by the NixOS module
    configText = ''
      # Flood compatibility shims for rakshasa rtorrent >= 0.15.1.
      # Flood detects JSON-RPC support and unconditionally calls
      # load.start_throw / load.throw and d.down.sequential[.set],
      # which only exist in the jesec fork. Without these, adding
      # torrents via the web UI returns "method not found".
      method.redirect = load.throw, load.normal
      method.redirect = load.start_throw, load.start
      method.insert = d.down.sequential, value|const, 0
      method.insert = d.down.sequential.set, value|const, 0

      # Override paths to use hidden directories (matching original config)
      session.path.set = /media/data/Unsorted/.session/
      log.open_file = "rtorrent", /media/data/Unsorted/.log/rtorrent.log
      log.add_output = "info", "rtorrent"

      # Watch directories for auto-loading torrents
      schedule2 = watch_start, 5, 5, "load.start=/media/data/Unsorted/.watch/start/*.torrent"
      schedule2 = watch_load, 6, 5, "load.normal=/media/data/Unsorted/.watch/load/*.torrent"

      # Enable DHT and peer exchange (module defaults to disabled)
      dht.mode.set = auto
      protocol.pex.set = yes
      trackers.use_udp.set = yes

      # PEX/tracker peers announce their own LAN addresses, which collide with ours
      # and trip the out-torrents firewall alert. Covers peers only; DHT ignores it.
      ipv4_filter.add_address = 10.0.0.0/8, unwanted
      ipv4_filter.add_address = 172.16.0.0/12, unwanted
      ipv4_filter.add_address = 192.168.0.0/16, unwanted
      ipv4_filter.add_address = 127.0.0.0/8, unwanted
      ipv4_filter.add_address = 169.254.0.0/16, unwanted
      ipv4_filter.add_address = 100.64.0.0/10, unwanted

      # The ISP's anti-DDoS blocked us for too many concurrent connection attempts.
      throttle.min_peers.normal.set = 10
      throttle.max_peers.normal.set = 40
      throttle.min_peers.seed.set = 5
      throttle.max_peers.seed.set = 20
      # 512 is the minimum rtorrent 0.16 accepts.
      network.max_open_sockets.set = 512

      # Throttle settings
      throttle.global_down.max_rate.set_kb = 0
      throttle.global_up.max_rate.set_kb = 2048

      # Move completed downloads to category folder based on custom1 label
      method.insert = d.get_finished_dir, simple, "cat=/media/data/Unsorted/,$d.custom1="
      method.insert = d.data_path, simple, "if=(d.is_multi_file), (cat,(d.directory),/), (cat,(d.directory),/,(d.name))"
      method.insert = d.move_to_complete, simple, "d.directory.set=$argument.1=; execute=mkdir,-p,$argument.1=; execute=mv,-u,$argument.0=,$argument.1=; d.save_full_session="
      method.set_key = event.download.finished,move_complete,"d.move_to_complete=$d.data_path=,$d.get_finished_dir="
    '';
  };

  systemd.services.rtorrent.unitConfig.RequiresMountsFor = "/media/data";
  systemd.services.rtorrent.serviceConfig = {
    # Increase file descriptor limit for rtorrent (194 torrents * files per torrent)
    LimitNOFILE = 65536;

    # The upstream module's stale-lock cleanup looks in dataDir/session, but our
    # session lives in .session/, so a hard power-off left rtorrent refusing to start.
    ExecStartPre = lib.mkAfter [
      "${pkgs.bash}/bin/bash -c '${pkgs.procps}/bin/pidof rtorrent || rm -f /media/data/Unsorted/.session/rtorrent.lock'"
    ];

    # Tighten the module's sandbox (ProtectSystem=full) to the one tree rtorrent
    # writes: downloads, finished-download moves, session and logs all live there.
    ProtectSystem = lib.mkForce "strict";
    ReadWritePaths = [ "/media/data/Unsorted" ];
    ProtectHome = true;
    MemoryDenyWriteExecute = true;

    # Seeding saturates the HDD; let MPD's reads go first (see hardware.nix).
    IOSchedulingClass = "idle";
  };

  # Create hidden directories and remove non-hidden ones the NixOS module creates
  systemd.tmpfiles.rules = [
    "d /media/data/Unsorted/.downloading 0775 torrents torrents -"
    "d /media/data/Unsorted/.session 0775 torrents torrents -"
    "d /media/data/Unsorted/.watch 0775 torrents torrents -"
    "d /media/data/Unsorted/.log 0775 torrents torrents -"
    "r /media/data/Unsorted/session - - - -"
    "r /media/data/Unsorted/watch - - - -"
    "r /media/data/Unsorted/log - - - -"
  ];

  # ============================================================
  # Flood - Modern web UI for rtorrent
  # ============================================================
  systemd.services.flood = {
    description = "Flood torrent web UI";
    after = [ "rtorrent.service" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig.RequiresMountsFor = "/media/data";

    # Flood's own login behind nginx's basic auth. --rtsocket is ignored with
    # --auth default: the rtorrent socket is set per user in the first-run
    # wizard and kept in /var/lib/flood.
    serviceConfig = {
      Type = "simple";
      User = "torrents";
      Group = "torrents";
      ExecStart = "${pkgs.flood}/bin/flood --host 127.0.0.1 --port 3000 --baseuri /torrents --rundir /var/lib/flood --auth default";
      Restart = "on-failure";
      StateDirectory = "flood";

      # Sandbox. No MemoryDenyWriteExecute — Node/V8 JIT needs W+X pages.
      # The rtorrent RPC socket in /run is reachable read-only (connect(2)
      # doesn't write the fs); deliberately NOT in ReadWritePaths so an
      # rtorrent restart (fresh /run/rtorrent) isn't hidden by a stale
      # bind mount. Unsorted is writable for "delete with data".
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
      ReadWritePaths = [ "/media/data/Unsorted" ];
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
    };
  };

  environment.systemPackages = [ pkgs.flood ];
}
