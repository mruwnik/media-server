{ config, lib, pkgs, ... }:

let
  primaryUser = config.ahiru.primaryUser.name;
in
{
  # File sharing is LAN-only: the router forwards 445, and remote viewing goes
  # through media.ahiru.pl/files/. nixos-fw is flushed on every reload, so -A
  # can't pile up.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -s 192.168.0.0/24 -p tcp -m multiport --dports 139,445 -j nixos-fw-accept
    iptables -A nixos-fw -s 192.168.0.0/24 -p udp -m multiport --dports 137,138 -j nixos-fw-accept
    ip6tables -A nixos-fw -s fe80::/10 -p tcp -m multiport --dports 139,445 -j nixos-fw-accept
  '';

  # ============================================================
  # Samba - Windows file sharing
  # ============================================================
  services.samba = {
    enable = true;
    openFirewall = false;  # We handle firewall above

    settings = {
      global = {
        workgroup = "AHIRU";
        "server string" = "ahiru";
        "netbios name" = "ahiru";

        # Security
        "security" = "user";
        "map to guest" = "never";
        "guest account" = "nobody";
        # No null-session listing of shares and accounts.
        "restrict anonymous" = "2";
        # Unsigned sessions can be relayed or altered by any LAN device.
        "server signing" = "mandatory";
        "server min protocol" = "SMB3";

        # Performance
        "socket options" = "TCP_NODELAY IPTOS_LOWDELAY";
        "use sendfile" = "yes";
        "aio read size" = "16384";
        "aio write size" = "16384";
        "min receivefile size" = "16384";

        # Disable printing
        "load printers" = "no";
        "printing" = "bsd";
        "printcap name" = "/dev/null";

        # macOS compatibility
        "fruit:aapl" = "yes";
        "vfs objects" = "fruit streams_xattr";
      };

      # Media shares - read-only, authenticated
      Films = {
        path = "/media/data/Films";
        browseable = "yes";
        "read only" = "yes";
        "guest ok" = "no";
        "valid users" = "${primaryUser} nadia rumun";
      };

      Anime = {
        path = "/media/data/Anime";
        browseable = "yes";
        "read only" = "yes";
        "guest ok" = "no";
        "valid users" = "${primaryUser} nadia rumun";
      };

      Serials = {
        path = "/media/data/Serials";
        browseable = "yes";
        "read only" = "yes";
        "guest ok" = "no";
        "valid users" = "${primaryUser} nadia rumun";
      };

      Music = {
        path = "/media/data/Music";
        browseable = "yes";
        "read only" = "yes";
        "guest ok" = "no";
        "valid users" = "${primaryUser} nadia rumun";
      };

      Books = {
        path = "/media/data/Books";
        browseable = "yes";
        "read only" = "yes";
        "guest ok" = "no";
        "valid users" = "${primaryUser} nadia rumun";
      };

      # Unsorted - read-write for uploads
      Unsorted = {
        path = "/media/data/Unsorted";
        browseable = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "valid users" = "${primaryUser} nadia";
        "create mask" = "0664";
        "directory mask" = "0775";
        "force user" = "torrents";
        "force group" = "torrents";
      };
    };
  };

  # Samba user/group (set password with: sudo smbpasswd -a <username>)
  users.groups.samba-users = {};

  systemd.tmpfiles.rules = [
    # Media directories - primaryUser:users owns most, torrents:users owns Unsorted
    # 'd' creates if missing, 'z' sets ownership on existing directories
    "d /media/data 0755 ${primaryUser} users -"
    "z /media/data 0755 ${primaryUser} users -"
    "d /media/data/Anime 0755 ${primaryUser} users -"
    "z /media/data/Anime 0755 ${primaryUser} users -"
    "d /media/data/Audio 0755 ${primaryUser} users -"
    "z /media/data/Audio 0755 ${primaryUser} users -"
    # 0775, not 0755: Books carries a g:users:rwx ACL (calibre writes via
    # `users`), and on an ACL'd dir chmod's group bits set the mask — 0755
    # would cap it to r-x on every switch/boot.
    "d /media/data/Books 0775 ${primaryUser} users -"
    "z /media/data/Books 0775 ${primaryUser} users -"
    "d /media/data/Films 0755 ${primaryUser} users -"
    "z /media/data/Films 0755 ${primaryUser} users -"
    "d /media/data/Music 0755 ${primaryUser} users -"
    "z /media/data/Music 0755 ${primaryUser} users -"
    "d /media/data/Serials 0755 ${primaryUser} users -"
    "z /media/data/Serials 0755 ${primaryUser} users -"
    "d /media/data/Unsorted 0775 torrents users -"
    "z /media/data/Unsorted 0775 torrents users -"
  ];

  # Torrents user for file ownership. UID 1001 is pinned: existing files on
  # /media/data are owned by it.
  users.users.torrents = {
    isSystemUser = true;
    uid = 1001;
    group = "torrents";
    home = "/media/data/Unsorted";
    description = "Torrent service user";
  };
  users.groups.torrents.gid = 1001;
}
