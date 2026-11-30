{
  description = "Standalone NixOS flake for mitac headless servers (isolated from desktop hosts)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      agenix,
      disko,
      ...
    }@inputs:
    let
      mkServerHost =
        {
          flakeTarget,
          hostModule,
          system ? "x86_64-linux",
          extraModules ? [ ],
        }:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit inputs flakeTarget; };
          modules = [
            hostModule
            home-manager.nixosModules.home-manager
            agenix.nixosModules.default
          ]
          ++ extraModules
          ++ [
            {
              system.configurationRevision = self.rev or self.dirtyRev or "dirty";
              nixpkgs.config.allowUnfree = true;

              home-manager = {
                useGlobalPkgs = true;
                useUserPackages = true;
                backupFileExtension = "backup";
                extraSpecialArgs = { inherit inputs flakeTarget; };
                users.mitac = import ./home/server.nix;
              };
            }
          ];
        };
    in
    {
      nixosConfigurations = {
        ubuntu = mkServerHost {
          flakeTarget = "ubuntu";
          hostModule = ./hosts/ubuntu;
          extraModules = [ disko.nixosModules.disko ];
        };
      };
    };
}
