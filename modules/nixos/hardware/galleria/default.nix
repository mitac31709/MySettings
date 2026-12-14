# GALLERIA desktop (i5-14400F + RTX 4070 SUPER) overrides beyond the
# desktop-nvidia profile, split by concern in this directory.
{ pkgs, ... }:

{
  imports = [
    ./graphics.nix
    ./audio.nix
    ./network.nix
    ./peripherals.nix
    ./power.nix
    ./virtualisation.nix
    ./gaming.nix
  ];

  # Windows-present open fonts (core/default.nix carries the CJK stack).
  fonts.packages = with pkgs; [
    cascadia-code
    biz-ud-gothic
  ];
}
