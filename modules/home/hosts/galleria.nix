# Home Manager layer for the `galleria` host (Windows 11 desktop
# GALLERIA_MITAC reproduced on NixOS).
#
# Each submodule wraps its whole configuration in
# `lib.mkIf (flakeTarget == "galleria")`, so importing this file is a
# no-op on chromebook/vaio. Imports cannot be conditional on `config`,
# hence the unconditional import list here plus per-module gating.
{ ... }:

{
  imports = [
    ./galleria-desktop.nix
    ./galleria-dev.nix
    ./galleria-ai.nix
    ./galleria-webmirror.nix
  ];
}
