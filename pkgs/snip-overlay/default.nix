# Windows Snipping Tool-style interactive screenshot overlay for Hyprland (C++20 + GTK4 + layer-shell).
{
  lib,
  stdenv,
  pkg-config,
  makeWrapper,
  gtk4,
  gtk4-layer-shell,
  cairo,
  nlohmann_json,
  grim,
  hyprland,
  coreutils,
}:

stdenv.mkDerivation {
  pname = "snip-overlay";
  version = "0.2.0";

  src = ./.;

  nativeBuildInputs = [
    pkg-config
    makeWrapper
  ];

  buildInputs = [
    gtk4
    gtk4-layer-shell
    cairo
    nlohmann_json
  ];

  doCheck = true;

  buildPhase = ''
    runHook preBuild

    # Link gtk4-layer-shell before wayland-client/gtk4 so Wayland protocol
    # interposition works natively without LD_PRELOAD.
    layer_flags="$(pkg-config --cflags --libs gtk4-layer-shell-0)"
    gtk_flags="$(pkg-config --cflags --libs gtk4 cairo)"
    cairo_flags="$(pkg-config --cflags --libs cairo)"

    "$CXX" -O2 -std=c++20 -Wall -Wextra -c snip_core.cpp $cairo_flags -o snip_core.o
    "$CXX" -O2 -std=c++20 -Wall -Wextra snip_overlay.cpp snip_core.o $layer_flags $gtk_flags -pthread -o snip-overlay
    "$CXX" -O2 -std=c++20 -Wall -Wextra test_snip_core.cpp snip_core.o $cairo_flags -o test_snip_core

    runHook postBuild
  '';

  checkPhase = ''
    runHook preCheck
    ./test_snip_core
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall

    install -Dm755 snip-overlay "$out/bin/snip-overlay"
    wrapProgram "$out/bin/snip-overlay" \
      --prefix PATH : "${
        lib.makeBinPath [
          grim
          hyprland
          coreutils
        ]
      }"

    runHook postInstall
  '';

  meta = {
    description = "Windows Snipping Tool-style interactive screenshot overlay for Hyprland";
    platforms = lib.platforms.linux;
    mainProgram = "snip-overlay";
  };
}
