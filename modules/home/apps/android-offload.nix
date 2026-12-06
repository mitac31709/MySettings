# RedMagic / Android compute & gaming offload (`phone` CLI, scrcpy, sshfs, desktop entries).
{
  lib,
  pkgs,
  ...
}:

let
  termuxSetupScript = ../../../scripts/termux/setup-redmagic.sh;

  phoneOffload = pkgs.writeShellApplication {
    name = "phone";
    runtimeInputs = [
      pkgs.android-tools
      pkgs.coreutils
      pkgs.curl
      pkgs.fuse3
      pkgs.gawk
      pkgs.gnugrep
      pkgs.openssh
      pkgs.rsync
      pkgs.scrcpy
      pkgs.sshfs
      pkgs.util-linux
    ];
    text = ''
      export PHONE_TERMUX_SETUP_SCRIPT=${lib.escapeShellArg "${termuxSetupScript}"}
      exec ${pkgs.bash}/bin/bash ${../../../scripts/phone-offload.sh} "$@"
    '';
  };
in
{
  home.packages = [
    pkgs.scrcpy
    pkgs.sshfs
    pkgs.rsync
    phoneOffload
  ];

  xdg.dataFile = {
    "applications/redmagic-gaming.desktop".text = ''
      [Desktop Entry]
      Type=Application
      Name=RedMagic Gaming (scrcpy)
      GenericName=Android Low-Latency Gaming Mirror
      Comment=120fps low-latency scrcpy with Opus audio and UHID keyboard/mouse/gamepad
      Exec=${lib.getExe phoneOffload} game
      Icon=input-gaming
      Terminal=false
      Categories=Game;Utility;
      StartupNotify=false
    '';

    "applications/redmagic-gaming-gamepad.desktop".text = ''
      [Desktop Entry]
      Type=Application
      Name=RedMagic Gaming — Gamepad Mode
      GenericName=Android Gamepad-Only Mirror
      Comment=120fps scrcpy with UHID gamepad only (for physical pad or input-remapper virtual Xbox pad)
      Exec=${lib.getExe phoneOffload} game --gamepad-only
      Icon=input-gaming
      Terminal=false
      Categories=Game;Utility;
      StartupNotify=false
    '';

    "applications/redmagic-virtual-app.desktop".text = ''
      [Desktop Entry]
      Type=Application
      Name=RedMagic Virtual Display (scrcpy)
      GenericName=Android Virtual App Window
      Comment=Offload heavy browser or Android apps to a 1080p virtual display via scrcpy
      Exec=${lib.getExe phoneOffload} app
      Icon=phone
      Terminal=false
      Categories=Network;Utility;
      StartupNotify=false
    '';
  };
}
