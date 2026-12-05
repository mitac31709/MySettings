# ASUS CX5500FE / delbin / volteer / DELBIN_XHVI
#
# Chromebook-specific overrides beyond the laptop role (../../laptop), split by concern in this directory.
{ ... }:

{
  imports = [
    ./audio.nix
    ./power.nix
    ./input.nix
  ];
}
