# Workstation profile: everything a personal laptop/desktop host shares.
# A new desktop host only needs hosts/<name>/{default,hardware-configuration}.nix
# that imports this profile plus its hardware module (modules/nixos/hardware/<name>).
#
#   core     - base system, nix settings, secrets, backup, remote builder, nix-ld, release tag
#   desktop  - Hyprland/COSMIC, greetd, console GUI, portals
#   laptop   - power, input, graphics, capsomnia
_:

{
  imports = [
    ../core
    ../desktop
    ../laptop
    ../core/backup.nix
    ../core/remote-builder.nix
    ../core/nix-ld.nix
    ../core/release.nix
  ];
}
