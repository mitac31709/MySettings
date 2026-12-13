# Lolifox Browser: privacy-focused Firefox fork (lolifox.app / Smolfox Patreon).
# Packaged from a local Patreon archive (`lib/machine.nix` lolifoxArchive)
# when present under an impure eval, mirroring the local Hiragino font pattern.
{
  lib,
  stdenv,
  src,
  autoPatchelfHook,
  copyDesktopItems,
  makeDesktopItem,
  makeWrapper,
  wrapGAppsHook3,
  alsa-lib,
  at-spi2-atk,
  at-spi2-core,
  atk,
  cairo,
  cups,
  dbus,
  dbus-glib,
  expat,
  ffmpeg,
  fontconfig,
  freetype,
  gdk-pixbuf,
  glib,
  gtk3,
  libdrm,
  libgbm,
  libGL,
  libnotify,
  libsecret,
  libva,
  libx11,
  libxcb,
  libxcomposite,
  libxcursor,
  libxdamage,
  libxext,
  libxfixes,
  libxi,
  libxkbcommon,
  libxrandr,
  libxshmfence,
  libXScrnSaver,
  libXtst,
  mesa,
  nspr,
  nss,
  pango,
  pciutils,
  pipewire,
  pulseaudio,
  systemd,
  udev,
  vulkan-loader,
  wayland,
  xdg-utils,
}:

let
  runtimeLibs = [
    alsa-lib
    cups
    ffmpeg
    libdrm
    libgbm
    libGL
    libnotify
    libsecret
    libva
    mesa
    pciutils
    pipewire
    pulseaudio
    systemd
    udev
    vulkan-loader
    wayland
  ];
in
stdenv.mkDerivation {
  pname = "lolifox";
  # Local Patreon archive. Not a flake input: modules/home/core/programs.nix
  # passes src only when the archive exists under an impure eval.
  version = "local";

  inherit src;

  nativeBuildInputs = [
    autoPatchelfHook
    copyDesktopItems
    makeWrapper
    wrapGAppsHook3
  ];

  buildInputs = [
    alsa-lib
    at-spi2-atk
    at-spi2-core
    atk
    cairo
    cups
    dbus
    dbus-glib
    expat
    ffmpeg
    fontconfig
    freetype
    gdk-pixbuf
    glib
    gtk3
    libdrm
    libgbm
    libGL
    libnotify
    libsecret
    libva
    libx11
    libxcb
    libxcomposite
    libxcursor
    libxdamage
    libxext
    libxfixes
    libxi
    libxkbcommon
    libxrandr
    libxshmfence
    libXScrnSaver
    libXtst
    mesa
    nspr
    nss
    pango
    pciutils
    pipewire
    pulseaudio
    stdenv.cc.cc.lib
    systemd
    udev
    vulkan-loader
    wayland
  ];

  runtimeDependencies = runtimeLibs;
  appendRunpaths = [ "$out/lib/lolifox" ];

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;
  dontWrapGApps = true;

  autoPatchelfIgnoreMissingDeps = [
    "libc.musl-x86_64.so.1"
    "libQt5Core.so.5"
    "libQt5Gui.so.5"
    "libQt5Widgets.so.5"
    "libQt6Core.so.6"
    "libQt6Gui.so.6"
    "libQt6Widgets.so.6"
  ];

  unpackPhase = ''
    runHook preUnpack
    mkdir -p unpacked
    tar -xf "$src" -C unpacked
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall

    binPath=""
    for candidate in lolifox lolifox-bin firefox firefox-bin; do
      binPath="$(find unpacked -maxdepth 4 -type f -name "$candidate" -perm -u+x | head -n 1 || true)"
      if [ -n "$binPath" ]; then
        break
      fi
    done

    if [ -z "$binPath" ]; then
      echo "lolifox: executable (lolifox / lolifox-bin / firefox / firefox-bin) not found in archive" >&2
      find unpacked -maxdepth 3 >&2
      exit 1
    fi

    srcDir="$(dirname "$binPath")"
    binName="$(basename "$binPath")"

    mkdir -p "$out/lib/lolifox" "$out/bin"
    cp -a "$srcDir/." "$out/lib/lolifox/"

    # Install hicolor icons from the extracted Gecko tree if present.
    for size in 16 32 48 64 128; do
      icon="$out/lib/lolifox/browser/chrome/icons/default/default''${size}.png"
      if [ -f "$icon" ]; then
        install -Dm644 "$icon" "$out/share/icons/hicolor/''${size}x''${size}/apps/lolifox.png"
      fi
    done
    if [ ! -e "$out/share/icons/hicolor/128x128/apps/lolifox.png" ]; then
      fallbackIcon="$(find "$out/lib/lolifox" -maxdepth 5 -type f \( -iname '*lolifox*.png' -o -iname '*default128*.png' -o -iname '*icon*.png' \) | head -n 1 || true)"
      if [ -n "$fallbackIcon" ]; then
        install -Dm644 "$fallbackIcon" "$out/share/icons/hicolor/128x128/apps/lolifox.png"
      fi
    fi

    printf '%s\n' "$binName" > .lolifox-bin-name

    runHook postInstall
  '';

  postFixup = ''
    binName="$(cat .lolifox-bin-name)"
    makeWrapper "$out/lib/lolifox/$binName" "$out/bin/lolifox" \
      "''${gappsWrapperArgs[@]}" \
      --prefix LD_LIBRARY_PATH : "$out/lib/lolifox:${lib.makeLibraryPath runtimeLibs}" \
      --prefix PATH : "${lib.makeBinPath [ xdg-utils ]}" \
      --set-default MOZ_ENABLE_WAYLAND 1 \
      --set-default MOZ_DBUS_REMOTE 1
  '';

  desktopItems = [
    (makeDesktopItem {
      name = "lolifox";
      desktopName = "Lolifox";
      genericName = "Web Browser";
      comment = "Privacy-focused Firefox-based web browser";
      exec = "lolifox %U";
      icon = "lolifox";
      categories = [
        "Network"
        "WebBrowser"
      ];
      mimeTypes = [
        "text/html"
        "text/xml"
        "application/xhtml+xml"
        "application/vnd.mozilla.xul+xml"
        "x-scheme-handler/http"
        "x-scheme-handler/https"
      ];
      startupNotify = true;
      startupWMClass = "lolifox";
    })
  ];

  meta = {
    description = "Privacy-focused Firefox-based web browser (local Patreon archive)";
    homepage = "https://lolifox.app";
    license = lib.licenses.mpl20;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    hydraPlatforms = [ ];
    mainProgram = "lolifox";
  };
}
