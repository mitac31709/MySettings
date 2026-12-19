# Croodenater Video: cross-platform video editor from BOOTH (https://yotuqu.booth.pm/items/9065986).
# Packaged via appimageTools.wrapType2 from the official Linux x86_64 AppImage inside the BOOTH zip.
# Because BOOTH requires login even for the ¥0 download, the zip is fetched via requireFile:
#   nix-store --add-fixed sha256 ~/Downloads/CroodenaterVideo-linux-x86_64-1.3.1.zip
{
  lib,
  requireFile,
  runCommand,
  unzip,
  appimageTools,
}:
let
  pname = "croodenater-video";
  version = "1.3.1";

  zipName = "CroodenaterVideo-linux-x86_64-${version}.zip";
  appimageName = "CroodenaterVideo-linux-x86_64-${version}.AppImage";

  zipSrc = requireFile {
    name = zipName;
    sha256 = "6e88073e9b0307a8b709622ee2f428fd35773f68748a14780d207452bd2e2c53";
    url = "https://yotuqu.booth.pm/items/9065986";
    message = ''
      Croodenater Video (${version}) requires downloading the Linux zip from BOOTH
      (login required even for the free version):
        https://yotuqu.booth.pm/items/9065986

      After downloading ${zipName}, add it to the Nix store with:
        nix-store --add-fixed sha256 ~/Downloads/${zipName}
    '';
  };

  appimage = runCommand appimageName { nativeBuildInputs = [ unzip ]; } ''
    unzip -p ${zipSrc} ${lib.escapeShellArg appimageName} > "$out"
    chmod +x "$out"
  '';

  appimageContents = appimageTools.extract {
    inherit pname version;
    src = appimage;
  };
in
appimageTools.wrapType2 {
  inherit pname version;
  src = appimage;

  extraPkgs =
    pkgs: with pkgs; [
      libglvnd
      vulkan-loader
      wayland
      libxkbcommon
      pipewire
      libpulseaudio
      alsa-lib
    ];

  extraInstallCommands = ''
    ln -s ${pname} "$out/bin/CroodenaterVideo"

    install -Dm644 "${appimageContents}/croodenater-video.desktop" \
      "$out/share/applications/croodenater-video.desktop"
    substituteInPlace "$out/share/applications/croodenater-video.desktop" \
      --replace-fail "Exec=CroodenaterVideo" "Exec=${pname} %U"

    install -Dm644 "${appimageContents}/croodenater-video.png" \
      "$out/share/icons/hicolor/512x512/apps/croodenater-video.png"
    install -Dm644 "${appimageContents}/croodenater-video.png" \
      "$out/share/pixmaps/croodenater-video.png"
  '';

  meta = {
    description = "Video editor with 3D timeline, subtitles, PSD lip-sync, and effects";
    homepage = "https://yotuqu.booth.pm/items/9065986";
    license = lib.licenses.unfree;
    mainProgram = pname;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
  };
}
