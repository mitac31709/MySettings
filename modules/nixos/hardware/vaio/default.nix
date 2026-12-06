# VAIO laptop (Intel 8th+ gen iGPU) overrides beyond ./laptop.nix.
{ ... }:

{
  imports = [
    ./audio.nix
    ./lte.nix
    ./power.nix
  ];
}
