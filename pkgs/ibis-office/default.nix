# ibisOffice: GPU-accelerated office suite for DOCX, XLSX, and PPTX (Rust + GPUI).
# Packaged from the official Linux x86_64 AppImage (extracts a standalone native ELF
# plus desktop/icon/artborders data, avoiding a heavy local Rust/GPUI source build).
{
  lib,
  stdenv,
  fetchurl,
  appimageTools,
  autoPatchelfHook,
  makeWrapper,
  fontconfig,
  freetype,
  libglvnd,
  libxcb,
  libxkbcommon,
  vulkan-loader,
  wayland,
}:
let
  pname = "ibis-office";
  version = "0.8.11";

  src = fetchurl {
    url = "https://github.com/ibisjp/ibis-office/releases/download/v${version}/ibisOffice-${version}-Linux.AppImage";
    hash = "sha256-INzd2x6ScExpBtz7wvvKxpibOqiDpCEM8X0f0QY8keA=";
  };

  appimageContents = appimageTools.extract { inherit pname version src; };
in
stdenv.mkDerivation {
  inherit pname version;
  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;

  nativeBuildInputs = [
    autoPatchelfHook
    makeWrapper
  ];

  buildInputs = [
    fontconfig
    freetype
    libxcb
    libxkbcommon
    stdenv.cc.cc.lib
    wayland
  ];

  installPhase = ''
    runHook preInstall

    install -Dm755 "${appimageContents}/usr/bin/ibisOffice" "$out/bin/ibisOffice"
    ln -s ibisOffice "$out/bin/ibis-office"

    install -Dm644 "${appimageContents}/usr/share/applications/ibisoffice.desktop" \
      "$out/share/applications/ibisoffice.desktop"

    mkdir -p "$out/share"
    cp -r --no-preserve=mode "${appimageContents}/usr/share/icons" "$out/share/"
    cp -r --no-preserve=mode "${appimageContents}/usr/share/ibisOffice" "$out/share/"
    cp -r --no-preserve=mode "${appimageContents}/usr/share/doc" "$out/share/"

    wrapProgram "$out/bin/ibisOffice" \
      --prefix LD_LIBRARY_PATH : "${
        lib.makeLibraryPath [
          fontconfig
          freetype
          libglvnd
          vulkan-loader
          wayland
        ]
      }"

    runHook postInstall
  '';

  meta = {
    description = "GPU-accelerated office suite for Word, Excel, and PowerPoint documents";
    homepage = "https://github.com/ibisjp/ibis-office";
    license = lib.licenses.agpl3Only;
    mainProgram = "ibisOffice";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
  };
}
