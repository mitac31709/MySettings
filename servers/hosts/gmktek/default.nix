# GMKtec NucBox G3 (Intel N100) headless home server host configuration.
{ ... }:

{
  imports = [
    ./hardware-configuration.nix
    ./disko.nix
    ../../modules/common.nix
    ../../modules/gmktek
  ];

  networking.hostName = "gmktek";

  # Match the NixOS release from the first install on this machine.
  system.stateVersion = "26.05";
}
