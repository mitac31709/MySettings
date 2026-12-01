# Capsomnia reproduction for NixOS/Hyprland: Caps Lock physical keep-awake switch,
# closed-lid display dimming/sleep, auto-off timer, hotspot keepalive, GTK4 settings,
# Rofi menu, and cpsm CLI (native C++20 implementation).
{
  lib,
  stdenv,
  pkg-config,
  makeWrapper,
  gtk4,
  glib,
  nlohmann_json,
  hyprland,
  hyprlock,
  brightnessctl,
  bluez,
  rofi,
  libnotify,
  iproute2,
  iputils,
  procps,
  systemd,
  coreutils,
  power-save ? null,
}:

stdenv.mkDerivation {
  pname = "capsomnia";
  version = "4.3.5-nixos.1";

  src = ./.;

  nativeBuildInputs = [
    pkg-config
    makeWrapper
  ];

  buildInputs = [
    gtk4
    glib
    nlohmann_json
  ];

  doCheck = true;

  buildPhase = ''
    runHook preBuild

    GIO_CFLAGS="$(pkg-config --cflags gio-2.0 gio-unix-2.0)"
    GIO_LIBS="$(pkg-config --libs gio-2.0 gio-unix-2.0)"
    GTK_CFLAGS="$(pkg-config --cflags gtk4)"
    GTK_LIBS="$(pkg-config --libs gtk4)"

    $CXX -std=c++20 -O2 -Wall -Wextra -c capsomnia_core.cpp -o capsomnia_core.o
    $CXX -std=c++20 -O2 -Wall -Wextra -c capsomnia_helperd_core.cpp -o capsomnia_helperd_core.o
    $CXX -std=c++20 -O2 -Wall -Wextra $GIO_CFLAGS -c capsomniad_core.cpp -o capsomniad_core.o

    $CXX -std=c++20 -O2 -Wall -Wextra capsomnia_helperd.cpp capsomnia_helperd_core.o capsomnia_core.o \
      -pthread -o capsomnia-helperd
    $CXX -std=c++20 -O2 -Wall -Wextra $GIO_CFLAGS capsomniad.cpp capsomniad_core.o capsomnia_core.o \
      $GIO_LIBS -pthread -o capsomniad
    $CXX -std=c++20 -O2 -Wall -Wextra cpsm.cpp capsomnia_core.o -pthread -o cpsm
    $CXX -std=c++20 -O2 -Wall -Wextra capsomnia_menu.cpp capsomnia_core.o -pthread -o capsomnia-menu
    $CXX -std=c++20 -O2 -Wall -Wextra $GTK_CFLAGS capsomnia_settings.cpp capsomnia_core.o \
      $GTK_LIBS -pthread -o capsomnia-settings

    $CXX -std=c++20 -O2 -Wall -Wextra $GIO_CFLAGS test_capsomnia.cpp capsomnia_core.o \
      capsomnia_helperd_core.o capsomniad_core.o $GIO_LIBS -pthread -o test_capsomnia

    runHook postBuild
  '';

  checkPhase = ''
    runHook preCheck
    ./test_capsomnia
    runHook postCheck
  '';

  installPhase = ''
        runHook preInstall

        mkdir -p "$out/libexec/capsomnia" "$out/bin" "$out/share/applications"

        for bin in capsomnia-helperd capsomniad cpsm capsomnia-menu capsomnia-settings; do
          install -Dm755 "$bin" "$out/libexec/capsomnia/$bin"
        done

        makeWrapper "$out/libexec/capsomnia/capsomnia-helperd" "$out/bin/capsomnia-helperd" \
          --prefix PATH : "${
            lib.makeBinPath [
              systemd
              coreutils
            ]
          }"

        makeWrapper "$out/libexec/capsomnia/capsomniad" "$out/bin/capsomniad" \
          --prefix PATH : "$out/bin:${
            lib.makeBinPath (
              [
                hyprland
                hyprlock
                brightnessctl
                bluez
                libnotify
                iproute2
                iputils
                procps
                systemd
                coreutils
              ]
              ++ lib.optional (power-save != null) power-save
            )
          }"

        makeWrapper "$out/libexec/capsomnia/cpsm" "$out/bin/cpsm" \
          --prefix PATH : "$out/bin:${
            lib.makeBinPath [
              systemd
              coreutils
            ]
          }"

        makeWrapper "$out/libexec/capsomnia/capsomnia-menu" "$out/bin/capsomnia-menu" \
          --prefix PATH : "$out/bin:${
            lib.makeBinPath [
              rofi
              libnotify
              systemd
              coreutils
            ]
          }"

        makeWrapper "$out/libexec/capsomnia/capsomnia-settings" "$out/bin/capsomnia-settings" \
          --prefix PATH : "$out/bin:${
            lib.makeBinPath [
              systemd
              coreutils
            ]
          }"

        ln -s "$out/bin/capsomnia-settings" "$out/bin/capsomnia"

        cat > "$out/share/applications/capsomnia.desktop" << EOF
    [Desktop Entry]
    Type=Application
    Name=Capsomnia
    Comment=Caps Lock physical keep-awake switch for closed-lid work
    Exec=$out/bin/capsomnia-settings
    Icon=preferences-system-power
    Terminal=false
    Categories=Utility;Settings;
    EOF

        runHook postInstall
  '';

  meta = {
    description = "Caps Lock physical keep-awake switch for closed-lid Linux/Hyprland laptops (Capsomnia clone)";
    platforms = lib.platforms.linux;
    mainProgram = "cpsm";
  };
}
