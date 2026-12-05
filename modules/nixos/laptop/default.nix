# Shared Intel laptop hardware stack (Chromebook and VAIO).
{ ... }:

{
  imports = [
    ./capsomnia.nix
    ./graphics.nix
    ./input.nix
    ./power.nix
  ];
}
