# OpenClaw Linux Desktop Companion (Tauri app for local and remote Gateways).
# Packaged from the official GitHub Release .deb matching pkgs.openclaw.
{
  lib,
  stdenv,
  fetchurl,
  dpkg,
  autoPatchelfHook,
  wrapGAppsHook3,
  cairo,
  gdk-pixbuf,
  glib,
  gst_all_1,
  gtk3,
  libayatana-appindicator,
  libsecret,
  libsoup_3,
  openssl,
  pango,
  webkitgtk_4_1,
}:

stdenv.mkDerivation rec {
  pname = "openclaw-desktop";
  version = "2026.10.5";

  src = fetchurl {
    url = "https://github.com/openclaw/openclaw/releases/download/v${version}/OpenClaw-${version}-amd64.deb";
    sha256 = "062c824c80890e46b10d731e50fa71f402b5e720169426e1fc9868b0b5e6d756";
  };

  nativeBuildInputs = [
    dpkg
    autoPatchelfHook
    wrapGAppsHook3
  ];

  buildInputs = [
    cairo
    gdk-pixbuf
    glib
    gst_all_1.gstreamer
    gst_all_1.gst-plugins-base
    gst_all_1.gst-plugins-good
    gst_all_1.gst-plugins-bad
    gst_all_1.gst-libav
    gtk3
    libayatana-appindicator
    libsecret
    libsoup_3
    openssl
    pango
    stdenv.cc.cc.lib
    webkitgtk_4_1
  ];

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;

  unpackPhase = ''
    runHook preUnpack
    dpkg-deb -x "$src" .
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/bin" "$out/lib" "$out/share"
    install -Dm755 usr/bin/openclaw-desktop "$out/bin/openclaw-desktop"
    cp -a usr/lib/OpenClaw "$out/lib/OpenClaw"
    cp -a usr/share/. "$out/share/"

    runHook postInstall
  '';

  preFixup = ''
    gappsWrapperArgs+=(
      --prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath [ libayatana-appindicator ]}"
    )
  '';

  meta = {
    description = "OpenClaw Linux desktop companion app for local and remote Gateways";
    homepage = "https://github.com/openclaw/openclaw";
    license = lib.licenses.mit;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "openclaw-desktop";
  };
}
