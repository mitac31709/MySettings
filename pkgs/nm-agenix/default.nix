# NetworkManager agenix profile deploy / sync / import helper (zero-dependency Go).
{
  lib,
  buildGoModule,
  makeWrapper,
  age,
  networkmanager,
}:

buildGoModule {
  pname = "nm-agenix";
  version = "0.1.0";

  src = ./.;
  vendorHash = null;

  nativeBuildInputs = [ makeWrapper ];

  postInstall = ''
    wrapProgram "$out/bin/nm-agenix" \
      --prefix PATH : "${
        lib.makeBinPath [
          age
          networkmanager
        ]
      }"
  '';

  meta = {
    description = "Deploy, sync, and import agenix-encrypted NetworkManager profiles";
    platforms = lib.platforms.linux;
    mainProgram = "nm-agenix";
  };
}
