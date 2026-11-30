# Check outdated flake.lock inputs and watched nixpkgs apps (zero-dependency Go).
{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "flake-update-check-flake";
  version = "0.1.0";

  src = ./.;
  vendorHash = null;

  meta = {
    description = "Check flake.lock inputs and watched nixpkgs packages for updates";
    platforms = lib.platforms.linux;
    mainProgram = "flake-update-check-flake";
  };
}
