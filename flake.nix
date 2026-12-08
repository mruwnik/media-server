{
  description = "NixOS configuration for ahiru.pl home server (Raspberry Pi 4)";

  inputs = {
    # Pi kernel/firmware/bootloader. Our nixpkgs follows theirs (never the
    # reverse) so the vendor kernel matches their cachix build instead of
    # rebuilding on the Pi for ~8h after every toolchain change.
    nixos-raspberrypi.url = "github:nvmd/nixos-raspberrypi/main";
    nixpkgs.follows = "nixos-raspberrypi/nixpkgs";

    # The channel itself. nvmd's pin trails it by weeks, so the daemons facing
    # the internet come from here (updates.nix); everything else stays on the
    # pin, where swapping a library would recompile its dependents on the Pi.
    nixpkgs-sec.url = "github:NixOS/nixpkgs/nixos-26.05";

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, nixos-raspberrypi, sops-nix, ... }@inputs: {
    # Full configuration with all services
    nixosConfigurations.ahiru = nixos-raspberrypi.lib.nixosSystem {
      system = "aarch64-linux";
      specialArgs = { inherit inputs; };
      modules = [
        nixos-raspberrypi.nixosModules.raspberry-pi-4.base
        sops-nix.nixosModules.sops
        ./hosts/ahiru
        # Null for a path: build, which has no commit to name.
        { system.configurationRevision = self.rev or self.dirtyRev or null; }
      ];
    };

    # Minimal base configuration for first-boot HDD installation
    nixosConfigurations.ahiru-base = nixos-raspberrypi.lib.nixosSystem {
      system = "aarch64-linux";
      specialArgs = { inherit inputs; };
      modules = [
        nixos-raspberrypi.nixosModules.raspberry-pi-4.base
        nixos-raspberrypi.nixosModules.sd-image
        sops-nix.nixosModules.sops
        ./hosts/ahiru/base.nix
      ];
    };

    # Build image: nix build '.#images.ahiru-base'
    images.ahiru-base = self.nixosConfigurations.ahiru-base.config.system.build.sdImage;
  };
}
