# Prepare VAIO to cross-build/eval aarch64 NixOS images (e.g. Raspberry Pi)
# via qemu-user binfmt emulation and the nixos-raspberrypi Cachix cache.
_:

{
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  # Match servers/flake.nix nixConfig so all local users can hit the
  # nixos-raspberrypi binary cache without requiring trusted-users.
  nix.settings = {
    extra-substituters = [ "https://nixos-raspberrypi.cachix.org" ];
    extra-trusted-public-keys = [
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
    ];
  };
}
