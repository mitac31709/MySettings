{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "povo-oasis";
  version = "1.1.0";
  src = ./.;
  vendorHash = null;
  env.CGO_ENABLED = 0;

  meta = {
    description = "API-based povo Data Oasis and data management client (local Web UI + CLI)";
    platforms = lib.platforms.linux;
    mainProgram = "povo-oasis";
  };
}
