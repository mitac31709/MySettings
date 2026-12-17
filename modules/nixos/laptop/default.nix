# Shared Intel laptop hardware stack (Chromebook and VAIO).
{ ... }:

{
  imports = [
    ./capsomnia.nix
    ./gaming.nix
    ./graphics.nix
    ./input.nix
    ./power-loop.nix
    ./power.nix
  ];
}
