{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "restore-helper";
  version = "1.0.0";
  src = ./.;
  vendorHash = null;

  meta = {
    description = "Native Go helper for restore-on-nixos tree moves, Vivaldi CRX extraction, and new-device scrubbing";
    platforms = lib.platforms.linux;
    mainProgram = "restore-helper";
  };
}
