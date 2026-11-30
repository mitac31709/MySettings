# Atomic JSONC/JSON deep-merge CLI (zero external Go dependencies).
{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "jsonc-merge";
  version = "0.1.0";

  src = ./.;
  vendorHash = null;

  meta = {
    description = "Deep-merge JSON overlays into writable JSON/JSONC config files";
    platforms = lib.platforms.linux;
    mainProgram = "jsonc-merge";
  };
}
