{
  description = "Standalone NixOS flake for mitac headless servers (isolated from desktop hosts)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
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
      agenix,
      disko,
      ...
    }@inputs:
    {
      nixosConfigurations.ubuntu = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = { inherit inputs; };
        modules = [
          ./hosts/ubuntu
          agenix.nixosModules.default
          disko.nixosModules.disko
          {
            system.configurationRevision = self.rev or self.dirtyRev or "dirty";
            nixpkgs.config.allowUnfree = true;
          }
        ];
      };
    };
}
