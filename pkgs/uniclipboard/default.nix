{
  lib,
  stdenv,
  src,
  version,
  dpkg,
  patchelf,
  wrapGAppsHook3,
  gtk3,
  libayatana-appindicator,
  glib,
  cairo,
  gdk-pixbuf,
}:

stdenv.mkDerivation {
  pname = "uniclipboard";
  inherit version src;

  nativeBuildInputs = [
    dpkg
    patchelf
    wrapGAppsHook3
  ];

  buildInputs = [
    gtk3
    libayatana-appindicator
    glib
    cairo
    gdk-pixbuf
  ];

  dontUnpack = true;
  dontPatchELF = true;
  dontWrapGApps = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out
    dpkg-deb -x $src unpacked
    cp -r unpacked/usr/. $out/
    rm $out/bin/uniclipboard
    ln -s $out/lib/uniclipboard/unic-desktop $out/bin/uniclipboard
    ln -s $out/lib/uniclipboard/unic $out/bin/unic
    ln -s $out/lib/uniclipboard/unic $out/bin/uniclip
    ln -s $out/lib/uniclipboard/unicd $out/bin/unicd

    runHook postInstall
  '';

  postFixup = ''
    # Adding RUNPATH relocates Go's writable .dynamic into its executable segment.
    # Change only the interpreter; the GTK wrapper supplies runtime library paths.
    patchelf --set-interpreter "${stdenv.cc.bintools.dynamicLinker}" $out/lib/uniclipboard/unic-desktop
    wrapGApp $out/bin/uniclipboard \
      --prefix LD_LIBRARY_PATH : "${
        lib.makeLibraryPath [
          gtk3
          libayatana-appindicator
          glib
          cairo
          gdk-pixbuf
        ]
      }"
  '';

  meta = {
    description = "End-to-end encrypted clipboard sync across devices";
    homepage = "https://uniclipboard.app";
    license = lib.licenses.agpl3Only;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "uniclipboard";
  };
}
