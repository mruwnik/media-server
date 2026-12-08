# Minimal bootable config for first-boot HDD installation
# After HDD boot, run: sudo nixos-rebuild switch --flake '.#ahiru'
{ config, pkgs, inputs, ... }:

{
  imports = [
    ./hardware.nix
    ../../modules/common/networking.nix
    ../../modules/common/users.nix
  ];

  networking.hostName = "ahiru";

  nixpkgs.config.allowUnfree = true;

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  # A cache miss that compiles in parallel exhausts 4GB RAM and hangs the Pi.
  nix.settings.max-jobs = 1;
  nix.settings.cores = 2;
  # The daemon builds outside every unit's sandbox and exec/egress tripwires.
  nix.settings.allowed-users = [ "root" "@wheel" ];

  time.timeZone = "Europe/Warsaw";

  environment.systemPackages = with pkgs; [
    vim
    git
    htop
    tmux
    curl
    wget
  ];

  services.openssh = {
    enable = true;
    # 2222 is what the router forwards to 22, and what clients are configured
    # with. At home the names resolve straight to the Pi (dns.nix), so it has
    # to answer there too; networking.nix opens 2222 to the LAN only.
    ports = [ 22 2222 ];
    openFirewall = false;
    # Keys come from nix only (/etc/ssh/authorized_keys.d): a service that can
    # write its own home must not be able to grant itself a login, and a
    # nologin shell does not stop `ssh -N -L`.
    authorizedKeysInHomedir = false;
    settings = {
      PasswordAuthentication = false;
      # Otherwise PAM still offers password prompts to brute-forcers.
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      AllowUsers = [ config.ahiru.primaryUser.name "git" ];
      AllowTcpForwarding = "no";
      AllowStreamLocalForwarding = "no";
    };
    extraConfig = ''
      Match User ${config.ahiru.primaryUser.name}
        AllowTcpForwarding yes
        AllowStreamLocalForwarding yes
    '';
    # Post-quantum hybrid host key alongside the classic ones; clients that
    # don't know the type just use ed25519.
    hostKeys = [
      { type = "mldsa44-ed25519"; path = "/etc/ssh/ssh_host_mldsa44_ed25519_key"; }
      { type = "ed25519"; path = "/etc/ssh/ssh_host_ed25519_key"; }
      { type = "rsa"; bits = 4096; path = "/etc/ssh/ssh_host_rsa_key"; }
    ];
  };

  system.stateVersion = "24.11";
}
