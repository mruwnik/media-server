{ config, lib, pkgs, ... }:

{
  # DHCP - router handles IP reservation
  networking.useDHCP = true;

  # One gateway, no routing: a redirect could only come from a LAN device
  # trying to put itself in the path. Globbed, because for a host the kernel
  # ORs `all` with the interface's own value, and `default` only reaches
  # interfaces created later.
  boot.kernel.sysctl = {
    "net.ipv4.conf.*.accept_redirects" = 0;
    "net.ipv6.conf.*.accept_redirects" = 0;
    "net.ipv4.conf.*.send_redirects" = 0;
    # Line disciplines are a recurring kernel bug source; nothing here loads one.
    "dev.tty.ldisc_autoload" = 0;
    "kernel.kexec_load_disabled" = 1;
  };

  # Firewall
  networking.firewall = {
    enable = true;

    allowedTCPPorts = [
      22    # SSH (services.openssh.openFirewall is off: it would open 2222 too)
      80    # HTTP (certbot, redirect)
      443   # HTTPS
      # LAN services added by their modules:
      # 445 139 - storage.nix
    ];

    allowedUDPPorts = [
      # 137 138 - storage.nix (NetBIOS)
    ];

    # sshd's second port, for LAN clients using the WAN port number.
    extraCommands = ''
      iptables -A nixos-fw -s 192.168.0.0/24 -p tcp --dport 2222 -j nixos-fw-accept
      ip6tables -A nixos-fw -s fe80::/10 -p tcp --dport 2222 -j nixos-fw-accept
    '';
  };
}
