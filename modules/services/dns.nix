{ config, lib, pkgs, ... }:

{
  # ============================================================
  # Blocky - DNS ad-blocking (replaces Pi-hole)
  # ============================================================

  # Allowlist file for domains that shouldn't be blocked
  environment.etc."blocky/allowlist.txt".text = ''
    # Filen cloud backup (WebDAV)
    webdav.filen.io
  '';

  # LAN only: a forwarded or DMZ'd 53 would make this an open resolver.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -s 192.168.0.0/24 -p udp --dport 53 -j nixos-fw-accept
    iptables -A nixos-fw -s 192.168.0.0/24 -p tcp --dport 53 -j nixos-fw-accept
  '';

  services.blocky = {
    enable = true;
    settings = {
      # Upstream DNS servers
      upstreams.groups.default = [
        "https://dns.cloudflare.com/dns-query"
        "https://dns.google/dns-query"
      ];
      # Both upstreams time out together during short WAN blips (no local
      # cause); 3 attempts x the 2s default gave up after ~6s.
      upstreams.timeout = "5s";

      # No IPv6 uplink: dialling the DoH servers' v6 addresses fails with
      # "network is unreachable" ~1.6k times a day.
      connectIPVersion = "v4";

      # Bootstrap DNS (for resolving DoH hostnames)
      bootstrapDns = [
        { upstream = "1.1.1.1"; }
        { upstream = "8.8.8.8"; }
      ];

      # DNS on all interfaces for LAN clients. The API has no auth (it can
      # switch blocking off), so it stays on loopback.
      ports = {
        dns = 53;
        http = "127.0.0.1:4000";
      };

      # Ad-blocking lists
      blocking = {
        denylists = {
          ads = [
            "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
            "https://adaway.org/hosts.txt"
            "https://v.firebog.net/hosts/AdguardDNS.txt"
          ];
          # urlhaus' own hostfile went 410 Gone; this is its maintained mirror.
          malware = [
            "https://malware-filter.gitlab.io/malware-filter/urlhaus-filter-hosts.txt"
          ];
        };
        # Allowlist for false positives
        allowlists = {
          ads = [
            "/etc/blocky/allowlist.txt"
          ];
        };
        clientGroupsBlock = {
          default = [ "ads" "malware" ];
        };
        # How to respond to blocked queries
        blockType = "zeroIp";
        # Refresh lists daily
        refreshPeriod = "24h";
      };

      # Local override: LAN clients must reach the Pi directly —
      # the router masquerades hairpinned traffic as the WAN IP, which
      # defeats nginx's `allow 192.168.0.0/24` (satisfy any) on /files/.
      # Blocky also answers every subdomain of a mapped name, so on the LAN
      # www.ahiru.pl resolves to the Pi too.
      customDNS = {
        customTTL = "1h";
        mapping = {
          "ahiru.pl" = "192.168.0.198";
          "media.ahiru.pl" = "192.168.0.198";
        };
      };

      # Caching
      caching = {
        minTime = "5m";
        maxTime = "30m";
        prefetching = true;
      };

      # Logging
      log.level = "info";
      # Per-query log to daily CSVs instead of the journal, where ~300k
      # queries/day crowded everything else out of the 500M cap.
      queryLog = {
        type = "csv";
        target = "/var/log/blocky";
        logRetentionDays = 14;
      };
    };
  };

  # Lists download once at startup then only every refreshPeriod; starting
  # before the DHCP route meant a day of no ad-blocking after every reboot.
  systemd.services.blocky.after = [ "network-online.target" ];
}
