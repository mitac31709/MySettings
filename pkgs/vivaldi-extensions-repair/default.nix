# Repair Vivaldi Web Store extensions from CRX cache / Chrome Web Store (zero-dependency Go).
{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "vivaldi-extensions-repair";
  version = "0.1.0";

  src = ./.;
  vendorHash = null;

  meta = {
    description = "Repair Vivaldi extension trees from CRX cache or Chrome Web Store";
    platforms = lib.platforms.linux;
    mainProgram = "vivaldi-extensions-repair";
  };
}
