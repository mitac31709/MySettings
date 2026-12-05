# ASUS CX5500FE / delbin Chromebook host configuration.
{ ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/workstation.nix
    ../../modules/nixos/hardware/chromebook
  ];

  # Match the NixOS release from the first install on this machine.
  system.stateVersion = "26.05";
}
