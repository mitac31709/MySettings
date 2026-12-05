# GMKtec NucBox G3 (Intel N100) headless home server host configuration.
{ ... }:

{
  imports = [
    ./hardware-configuration.nix
    ./disko.nix
    ../../modules/common.nix
    ../../modules/ubuntu/base.nix
    ../../modules/ubuntu/default.nix
    ../../modules/ubuntu/backup.nix
    ../../modules/ubuntu/release.nix
  ];

  networking.hostName = "ubuntu";

  # Match the NixOS release from the first install on this machine.
  system.stateVersion = "26.05";
}
