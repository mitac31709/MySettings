# Capsomnia reproduction for NixOS/Hyprland: Caps Lock physical keep-awake switch,
# closed-lid display dimming/sleep, auto-off timer, hotspot keepalive, GTK4 settings,
# Rofi menu, and cpsm CLI (native C++20 implementation).
{
  lib,
  stdenv,
  stdenvNoCC,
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

let
  version = "4.3.5-nixos.1";

  # Pure C++ build + unit tests, isolated from runtime wrapper PATH dependencies
  # (hyprland, systemd, power-save, etc.) so runtime-only updates do not trigger
  # a full C++ recompilation.
  unwrapped = stdenv.mkDerivation {
    pname = "capsomnia-unwrapped";
    inherit version;

    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./Makefile
        (lib.fileset.fileFilter (file: file.hasExt "cpp" || file.hasExt "hpp") ./.)
      ];
    };

    nativeBuildInputs = [ pkg-config ];

    buildInputs = [
      gtk4
      glib
      nlohmann_json
    ];

    enableParallelBuilding = true;
    buildFlags = [
      "all"
      "test_capsomnia"
    ];

    doCheck = true;
    checkPhase = ''
      runHook preCheck
      ./test_capsomnia
      runHook postCheck
    '';

    installPhase = ''
      runHook preInstall

      mkdir -p "$out/libexec/capsomnia"
      for bin in capsomnia-helperd capsomniad cpsm capsomnia-menu capsomnia-settings; do
        install -Dm755 "$bin" "$out/libexec/capsomnia/$bin"
      done

      runHook postInstall
    '';

    meta = {
      description = "Caps Lock physical keep-awake switch for closed-lid Linux/Hyprland laptops (unwrapped binaries)";
      platforms = lib.platforms.linux;
    };
  };
in
stdenvNoCC.mkDerivation {
  pname = "capsomnia";
  inherit version;

  dontUnpack = true;
  dontBuild = true;

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
        runHook preInstall

        mkdir -p "$out/bin" "$out/share/applications"

        makeWrapper "${unwrapped}/libexec/capsomnia/capsomnia-helperd" "$out/bin/capsomnia-helperd" \
          --prefix PATH : "${
            lib.makeBinPath [
              systemd
              coreutils
            ]
          }"

        makeWrapper "${unwrapped}/libexec/capsomnia/capsomniad" "$out/bin/capsomniad" \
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

        makeWrapper "${unwrapped}/libexec/capsomnia/cpsm" "$out/bin/cpsm" \
          --prefix PATH : "$out/bin:${
            lib.makeBinPath [
              systemd
              coreutils
            ]
          }"

        makeWrapper "${unwrapped}/libexec/capsomnia/capsomnia-menu" "$out/bin/capsomnia-menu" \
          --prefix PATH : "$out/bin:${
            lib.makeBinPath [
              rofi
              libnotify
              systemd
              coreutils
            ]
          }"

        makeWrapper "${unwrapped}/libexec/capsomnia/capsomnia-settings" "$out/bin/capsomnia-settings" \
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

  passthru = {
    inherit unwrapped;
  };

  meta = {
    description = "Caps Lock physical keep-awake switch for closed-lid Linux/Hyprland laptops (Capsomnia clone)";
    platforms = lib.platforms.linux;
    mainProgram = "cpsm";
  };
}
