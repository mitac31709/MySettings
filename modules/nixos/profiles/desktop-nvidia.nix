# Desktop NVIDIA profile: everything a personal NVIDIA desktop host shares.
# Peer of workstation.nix for desktops without a laptop battery/iGPU: no
# laptop/graphics.nix (Intel iGPU), no laptop/power.nix (battery/thermald),
# and no core/remote-builder.nix (a desktop is a builder target, not a
# builder client — vaio/chromebook offload builds TO this host instead).
#
#   core     - base system, nix settings, secrets, backup, nix-ld, release tag
#   desktop  - Hyprland/COSMIC, greetd, console GUI, portals
#   input    - keyd Ctrl+Alt+Del OOM + CapsLock->KEY_MACRO (shared with laptops)
#   capsomnia - Capsomnia Keep-Awake (shared with laptops)
_:

{
  imports = [
    ../core
    ../desktop
    ../laptop/input.nix
    ../laptop/capsomnia.nix
    ../core/backup.nix
    ../core/nix-ld.nix
    ../core/release.nix
  ];
}
