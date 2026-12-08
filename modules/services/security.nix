{ config, lib, pkgs, ... }:

let
  # Service users that never initiate off-box connections; any NEW outbound
  # flow from them is logged and alerted on by tests/checks/security.sh.
  # mcp is logged too (it legitimately calls a few APIs) for the daily review.
  # Static users only: a name iptables can't resolve aborts the firewall.
  silentUsers = [ "nginx" "mpd" "radicale" ];
  watchedUsers = silentUsers ++ [ "mcp" ];
  # Byte counters for log-review's Traffic section; position + 1 is the user's connmark.
  accountedUsers = [ "torrents" ] ++ watchedUsers;
  # Services whose every exec is recorded; tests/checks/security.sh alerts on
  # the first four and, until their normal set is known, only reports the rest.
  # blog, filen and acme are left out: their units are shell scripts on timers
  # (git, node, lego every few minutes), so there is no quiet baseline.
  execWatchedUsers = [ "torrents" "nginx" "mpd" "radicale" "mcp" "calibre" "crowdsec" ];
  forEachUser = users: f: lib.concatLines (lib.imap1 f users);
  # The module links each local parser/scenario under its store-hash name and
  # never removes the old link. CrowdSec keeps one file per item name (the last
  # in sort order), so an outdated whitelist stayed live after every edit.
  crowdsecRelink = pkgs.writeShellScript "crowdsec-relink-local-config" ''
    ${pkgs.findutils}/bin/find /etc/crowdsec -type l -lname '/nix/store/*' -delete
    ${pkgs.systemd}/bin/systemd-tmpfiles --create --prefix=/etc/crowdsec
  '';
in
{
  networking.firewall.extraCommands = ''
    ip46tables -D OUTPUT -j out-watch 2>/dev/null || true
    ip46tables -D OUTPUT -j acct-out 2>/dev/null || true
    ip46tables -D INPUT -j acct-in 2>/dev/null || true
    for chain in out-watch out-torrents out-block acct-in acct-out; do
      ip46tables -F $chain 2>/dev/null || ip46tables -N $chain
    done

    # rtorrent (and Flood, same uid) only needs public peers and trackers; the
    # LAN and remote-admin/mail ports are pivot targets. Loopback (local DNS) is
    # exempt via out-watch's lo rule, and the router is resolv.conf's fallback.
    # DHT/PEX peers advertise their own private addresses, so only our LAN and
    # the admin ports are alerted on; other private ranges are rejected quietly.
    # ipv4_filter keeps peer connections off private ranges, but the DHT ignores
    # it, so its pings to LAN nodes are expected and rejected quietly too.
    ip46tables -A out-block -m limit --limit 6/min --limit-burst 20 -j LOG --log-prefix "out-block rtorrent: "
    ip46tables -A out-block -j REJECT
    iptables -A out-torrents -d 192.168.0.1 -p udp --dport 53 -j RETURN
    iptables -A out-torrents -d 192.168.0.1 -p tcp --dport 53 -j RETURN
    iptables -A out-torrents -d 192.168.0.0/16 -p udp --sport ${toString config.services.rtorrent.port} -j REJECT
    iptables -A out-torrents -d 192.168.0.0/24 -j out-block
    ip46tables -A out-torrents -p tcp -m multiport --dports 22,23,25,445,465,587,3389 -j out-block
    ${lib.concatMapStrings (net: ''
      iptables -A out-torrents -d ${net} -j REJECT
    '') [ "192.168.0.0/16" "10.0.0.0/8" "172.16.0.0/12" "100.64.0.0/10" "169.254.0.0/16" ]}
    ip6tables -A out-torrents -d fc00::/7 -j REJECT
    ip6tables -A out-torrents -d fe80::/10 -j REJECT

    # Loopback is these services' normal traffic and stays unlogged, except
    # DNS: blocky forwards any name upstream, so a lookup is a way off the box
    # that leaves no out-watch line. (resolv.conf names the LAN address, which
    # also routes via lo.)
    ${lib.concatMapStrings (u: ''
      ip46tables -A out-watch -o lo -p udp --dport 53 -m owner --uid-owner ${u} -m conntrack --ctstate NEW \
        -m limit --limit 6/min --limit-burst 20 -j LOG --log-prefix "lo-dns ${u}: "
      ip46tables -A out-watch -o lo -p tcp --dport 53 --syn -m owner --uid-owner ${u} \
        -m limit --limit 6/min --limit-burst 20 -j LOG --log-prefix "lo-dns ${u}: "
    '') silentUsers}
    ip46tables -A out-watch -o lo -j RETURN
    ip46tables -A out-watch -m owner --uid-owner torrents -m conntrack --ctstate NEW -j out-torrents
    ${lib.concatMapStrings (u: ''
      ip46tables -A out-watch -m owner --uid-owner ${u} -p tcp --syn -m conntrack --ctstate NEW \
        -m limit --limit 6/min --limit-burst 20 -j LOG --log-prefix "out-watch ${u}: "
      ip46tables -A out-watch -m owner --uid-owner ${u} ! -p tcp -m conntrack --ctstate NEW \
        -m limit --limit 6/min --limit-burst 20 -j LOG --log-prefix "out-watch ${u}: "
    '') watchedUsers}
    ip46tables -A OUTPUT -j out-watch

    # Outbound bytes by socket owner; the connmark carries the owner over to the
    # inbound half of the same flows, where the owner match can't see.
    ip46tables -A acct-out -o lo -j RETURN
    ${forEachUser accountedUsers (i: u: ''
      ip46tables -A acct-out -m owner --uid-owner ${u} -m comment --comment "out ${u}" -j CONNMARK --set-xmark ${toString i}/0xff
    '')}
    ip46tables -A acct-in -i lo -j RETURN
    # A peer's SYN arrives before rtorrent's socket has marked the flow.
    ip46tables -A acct-in -p tcp --dport ${toString config.services.rtorrent.port} -m conntrack --ctstate NEW -j CONNMARK --set-xmark 1/0xff
    ${forEachUser accountedUsers (i: u: ''
      ip46tables -A acct-in -m connmark --mark ${toString i}/0xff -m comment --comment "in ${u}" -j RETURN
    '')}
    # A reload resets the counters; log-review reads this to flag a partial day.
    ip46tables -A acct-in -m comment --comment "since $(date +%s)"
    ip46tables -I INPUT 1 -j acct-in
    ip46tables -A OUTPUT -j acct-out
  '';

  networking.firewall.extraStopCommands = ''
    ip46tables -D OUTPUT -j out-watch 2>/dev/null || true
    ip46tables -D OUTPUT -j acct-out 2>/dev/null || true
    ip46tables -D INPUT -j acct-in 2>/dev/null || true
  '';

  # Tripwire: these services run no programs beyond a known handful, so every
  # exec they make is recorded and tests/checks/security.sh compares the
  # command lines against tests/checks/svc-exec.expected. No exemptions here:
  # ppid=1 (systemd's own ExecStart) is also what an orphaned process has, and
  # coreutils is one binary for mv, cat, cp and dd alike. b32 because a 32-bit
  # ARM binary's execve is a different syscall table.
  security.auditd.enable = true;
  # ~13 MB a day before Flood's `df` (every 10 s) was recorded; some 20 MB
  # with it. Unrotated it was one 400 MB file that the hourly check's ausearch
  # read end to end.
  security.auditd.settings = {
    max_log_file = 50;
    max_log_file_action = "rotate";
    num_logs = 6;
  };
  security.audit = {
    enable = true;
    rules = [
      # systemd loads/unloads cgroup BPF on every unit start: ~25k BPF records
      # (+ SYSCALL/PROCTITLE each) a day, most of the journal's volume.
      "-a never,exclude -F msgtype=BPF"
    # b32 last: auditctl -R stops at a rule it rejects.
    ] ++ lib.concatMap (arch: map (u:
      "-a always,exit -F arch=${arch} -S execve,execveat -F success=1 -F uid=${u} -k svc-exec"
    ) execWatchedUsers) [ "b64" "b32" ];
  };

  # Bans IPs that brute-force sshd or probe nginx, and pulls the community
  # blocklist in exchange for reporting our own bans (IP + scenario only:
  # console context sharing is off and the engine isn't enrolled).
  services.crowdsec = {
    enable = true;
    autoUpdateService = true;
    hub.collections = [ "crowdsecurity/linux" "crowdsecurity/sshd" "crowdsecurity/nginx" ];
    localConfig = {
      acquisitions = [
        { source = "journalctl"; journalctl_filter = [ "_SYSTEMD_UNIT=sshd.service" ]; labels.type = "syslog"; }
        { source = "file"; filenames = [ "/var/log/nginx/access.log" "/var/log/nginx/error.log" ]; labels.type = "nginx"; }
      ];
      # The rest of the LAN stays bannable: the hub's crowdsecurity/whitelists
      # (all private ranges) is not installed.
      parsers.s02Enrich = [{
        name = "ahiru/whitelists";
        description = "Own static WAN IP (LAN clients hairpinning via the router), the laptop's reserved LAN IP and the Claude.ai MCP connector";
        whitelist = {
          reason = "own traffic";
          ip = [ "195.22.98.199" "192.168.0.105" ];
          cidr = [ "160.79.104.0/21" ];
        };
      }];
      # The hub's http-generic-bf leaks one failure per 10s, so a patient
      # guesser never fills it. Radicale checks passwords itself, so its
      # failures only show as access-log 401s; the ones without a username are
      # every DAV client's first, unauthenticated request.
      scenarios = [{
        type = "leaky";
        name = "ahiru/http-auth-slow-bf";
        description = "Slow basic-auth guessing against nginx or Radicale";
        filter = "evt.Meta.service == 'http' && (evt.Meta.sub_type == 'auth_fail' || (evt.Meta.log_type == 'http_access-log' && evt.Meta.http_status == '401' && evt.Meta.http_path startsWith '/radicale/' && evt.Parsed.remote_user not in ['', '-']))";
        groupby = "evt.Meta.source_ip";
        capacity = 10;
        leakspeed = "5m";
        blackhole = "5m";
        labels = {
          confidence = 3;
          spoofable = 0;
          classification = [ "attack.T1110" ];
          behavior = "http:bruteforce";
          label = "HTTP slow bruteforce";
          service = "http";
          remediation = true;
        };
      }];
      profiles = [{
        name = "default_ip_remediation";
        filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Ip'" ];
        decisions = [{ type = "ban"; duration = "4h"; }];
        on_success = "break";
      }];
    };
    settings = {
      # 8080 is myMPD.
      general.api.server = { enable = true; listen_uri = "127.0.0.1:8095"; };
      lapi.credentialsFile = "/var/lib/crowdsec/state/local_api_credentials.yaml";
      capi.credentialsFile = "/var/lib/crowdsec/state/online_api_credentials.yaml";
    };
  };

  systemd.services.crowdsec.serviceConfig = {
    # nixpkgs#509038: PrivateUsers drops the supplementary groups, so journal and
    # nginx log acquisition silently read nothing.
    PrivateUsers = lib.mkForce false;
    # Every start runs `cscli hub update`, which fails if blocky isn't up yet.
    Restart = "on-failure";
    # "-": a failed relink must not keep crowdsec down; the hourly check
    # reports leftover links.
    ExecStartPre = lib.mkAfter [ "-+${crowdsecRelink}" ];
  };
  # Local parsers and scenarios reach the unit only through tmpfiles links, so
  # editing them would not restart it.
  systemd.services.crowdsec.restartTriggers =
    [ (builtins.hashString "sha256" (builtins.toJSON config.services.crowdsec.localConfig)) ];
  # go-re2 runs on wazero's interpreter here: compiling the grok patterns takes
  # >15 min of CPU instead of ~5s with Go's regexp.
  systemd.services.crowdsec.environment = {
    CROWDSEC_FEATURE_RE2_DISABLE_GROK_SUPPORT = "true";
    # Live heap is 15-35 MiB and GOGC=100 lets it double before collecting.
    # 12 days of daily hub reloads never reserved more than ~105 MiB of heap,
    # so the soft limit only bites on something abnormal.
    GOGC = "50";
    GOMEMLIMIT = "150MiB";
  };
  # Only nginx's logs: group nginx would also open the TLS keys (acme:nginx
  # 0640) to a daemon that parses attacker-written lines. The default ACL
  # covers files created after a rotation. An activation script, so it is in
  # place before crowdsec restarts without the group.
  system.activationScripts.crowdsecNginxLogs = lib.stringAfter [ "users" ] ''
    install -d -o nginx -g nginx -m 0750 /var/log/nginx
    ${pkgs.acl}/bin/setfacl -R -m u:crowdsec:rX /var/log/nginx
    ${pkgs.acl}/bin/setfacl -d -m u:crowdsec:r /var/log/nginx
  '';
  # The module's setup runs `cscli machines add` before `capi register`, and the
  # former refuses to start without the CAPI credentials file.
  systemd.tmpfiles.rules = [
    "f /var/lib/crowdsec/state/online_api_credentials.yaml 0600 crowdsec crowdsec -"
  ];
  # The bouncer-register script calls the unwrapped cscli, which only looks here.
  environment.etc."crowdsec/config.yaml".source =
    (pkgs.formats.yaml { }).generate "crowdsec.yaml" config.services.crowdsec.settings.general;

  services.crowdsec-firewall-bouncer.enable = true;
  # With DynamicUser its StateDirectory=crowdsec moves /var/lib/crowdsec into
  # /var/lib/private, where crowdsec.service (no StateDirectory) can't reach it.
  systemd.services.crowdsec-firewall-bouncer-register.serviceConfig.DynamicUser = lib.mkForce false;
  # The sandboxed crowdsec user can't reload via polkit (Access denied, exit 4); "+" runs it as root.
  systemd.services.crowdsec-update-hub.serviceConfig.ExecStartPost =
    lib.mkForce "+${pkgs.systemd}/bin/systemctl reload crowdsec.service";
  # nixpkgs blanks upstream's ExecReload (it uses /bin/kill), which makes that reload exit 3.
  systemd.services.crowdsec.serviceConfig.ExecReload = lib.mkForce [ " " "${pkgs.coreutils}/bin/kill -HUP $MAINPID" ];
  # Upstream only Requires= it, so the bouncer races the API key into existence.
  systemd.services.crowdsec-firewall-bouncer.after = [ "crowdsec-firewall-bouncer-register.service" ];
}
