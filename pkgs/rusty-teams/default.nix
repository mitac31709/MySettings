# Rusty Teams: fast, native Microsoft Teams chat client (danieldaeschle/rusty-teams).
# Packaged from the official Linux x86_64 .deb release (updated by `flake-update`).
{
  lib,
  stdenv,
  fetchurl,
  dpkg,
  alsa-lib,
  fontconfig,
  freetype,
  glib,
  libdrm,
  libgbm,
  libGL,
  libpulseaudio,
  libva,
  libx11,
  libxcb,
  libxcomposite,
  libxdamage,
  libxext,
  libxfixes,
  libxkbcommon,
  libxrandr,
  mesa,
  mpv-unwrapped,
  pipewire,
  vulkan-loader,
  wayland,
}:

let
  # Direct ELF NEEDED + dlopen runtime libraries (windowing, wgpu, WebRTC calls, video playback).
  # Matches upstream flake.nix `runtimeLibraries` and packaging/linux/nfpm.yaml.
  runtimeLibs = [
    alsa-lib
    fontconfig
    freetype
    glib
    libdrm
    libgbm
    libGL
    libpulseaudio
    libva
    libx11
    libxcb
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxrandr
    mesa
    mpv-unwrapped
    pipewire
    stdenv.cc.cc.lib
    vulkan-loader
    wayland
  ];
in
stdenv.mkDerivation rec {
  pname = "rusty-teams";
  version = "0.11.0";

  src = fetchurl {
    url = "https://github.com/danieldaeschle/rusty-teams/releases/download/v${version}/rusty-teams-${version}-linux-x86_64.deb";
    hash = "sha256-UjWEB4cOp7NLutefu2n6NuGxjOnv/Ou3f9v7dbtB2jE=";
  };

  nativeBuildInputs = [ dpkg ];

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;
  dontPatchELF = true;

  unpackPhase = ''
    runHook preUnpack
    dpkg-deb -x "$src" .
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/bin" "$out/libexec/rusty-teams" "$out/share"
    install -Dm755 usr/bin/teams "$out/libexec/rusty-teams/teams"

    # Invoke glibc's dynamic linker directly on the untouched binary: patchelf
    # corrupts mold-linked RELR/relative relocations (`elf_machine_rela_relative`),
    # and `--library-path` provides dlopen libraries without leaking LD_LIBRARY_PATH
    # into browser processes launched for OAuth sign-in.
    cat > "$out/bin/teams" <<EOF
    #!${stdenv.shell}
    exec ${stdenv.cc.bintools.dynamicLinker} \
      --library-path "${lib.makeLibraryPath runtimeLibs}\''${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}" \
      --argv0 "\$0" \
      "$out/libexec/rusty-teams/teams" "\$@"
    EOF
    chmod 0755 "$out/bin/teams"

    cp -a usr/share/. "$out/share/"
    substituteInPlace "$out/share/applications/rusty-teams.desktop" \
      --replace-fail "Exec=teams" "Exec=$out/bin/teams"

    runHook postInstall
  '';

  meta = {
    description = "A fast, native Microsoft Teams chat client";
    homepage = "https://github.com/danieldaeschle/rusty-teams";
    license = lib.licenses.mit;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "teams";
  };
}
