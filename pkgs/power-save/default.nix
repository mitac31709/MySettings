# User-space power-save mode controller and watcher (zero-dependency Go).
{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "power-save";
  version = "0.1.0";

  src = ./.;
  vendorHash = null;

  meta = {
    description = "Power-save mode controller and battery/AC auto-switch watcher";
    platforms = lib.platforms.linux;
    mainProgram = "power-save";
  };
}
