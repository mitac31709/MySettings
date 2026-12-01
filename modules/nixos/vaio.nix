# VAIO laptop (Intel 8th+ gen iGPU) overrides beyond ./laptop.nix.
{ ... }:

{
  imports = [
    ./vaio/aarch64-build.nix
    ./vaio/audio.nix
    ./vaio/lte.nix
    ./vaio/power.nix
  ];
}
