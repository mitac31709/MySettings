{
  description = "Standalone NixOS flake for mitac headless servers (isolated from desktop hosts)";

  nixConfig = {
    extra-substituters = [ "https://nixos-raspberrypi.cachix.org" ];
    extra-trusted-public-keys = [
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
    ];
  };

  inputs = {
    # Track the latest stable NixOS release for server stability.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Raspberry Pi 5 vendor kernel, firmware, bootloader, and SD image support.
    # Do not follow nixpkgs so builds hit nixos-raspberrypi.cachix.org.
    nixos-raspberrypi.url = "github:nvmd/nixos-raspberrypi/main";
  };

  outputs =
    {
      self,
      nixpkgs,
      agenix,
      disko,
      nixos-raspberrypi,
      ...
    }@inputs:
    {
      nixosConfigurations = {
        gmktek = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = { inherit inputs; };
          modules = [
            ./hosts/gmktek
            agenix.nixosModules.default
            disko.nixosModules.disko
            {
              system.configurationRevision = self.rev or self.dirtyRev or "dirty";
              nixpkgs.config.allowUnfree = true;
            }
          ];
        };

        # Raspberry Pi 5 (8GB, aarch64) headless server.
        raspberrypi = nixos-raspberrypi.lib.nixosSystem {
          specialArgs = {
            inherit inputs;
            flakeTarget = "raspberrypi";
          };
          modules = [
            agenix.nixosModules.default
            ./hosts/raspberrypi
          ];
        };
      };

      packages.x86_64-linux = {
        tilion-fortress =
          let
            pkgs = import nixpkgs {
              system = "x86_64-linux";
              config.allowUnfree = true;
            };
          in
          pkgs.callPackage ./pkgs/tilion-fortress { };
      };

      packages.aarch64-linux = {
        # Pre-configured flashable SD card image for Raspberry Pi 5.
        raspberrypi-sd-image =
          (nixos-raspberrypi.lib.nixosSystem {
            specialArgs = {
              inherit inputs;
              flakeTarget = "raspberrypi";
            };
            modules = [
              agenix.nixosModules.default
              nixos-raspberrypi.nixosModules.sd-image
              ./hosts/raspberrypi
            ];
          }).config.system.build.sdImage;
      };
    };
}
