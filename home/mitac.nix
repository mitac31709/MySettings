# Home Manager entry for mitac: identity + session/program imports.
{ ... }:

{
  imports = [
    ./flake-tools.nix
    ./agent-skills.nix
    ./android-offload.nix
    ./local-llm.nix
    ./povo-oasis.nix
    ./hotspot.nix
    ./icloud-calendar.nix
    ./hermes.nix
    ./secrets.nix
    ./shell.nix
    ./programs.nix
    ./startup-sound.nix
    ./meltype.nix
    ./clipboard.nix
    ./cursor.nix
    ./grok-bot.nix
    ./t3code.nix
    ./lan-mouse.nix
    ./rquickshare.nix
    ./taildrop.nix
    ./uniclipboard.nix
    ./vivaldi-extensions-repair.nix
    ./vivaldi-pwa-desktop.nix
    ./jquake.nix
    ./capsomnia.nix
    ./power-save.nix
    ./activitywatch.nix
    ./whatpulse.nix
    ./hyprland.nix
    ./x-likes-wallpaper.nix
    ./ws10-dashboard.nix
    ./niri.nix
  ];

  home = {
    username = "mitac";
    homeDirectory = "/home/mitac";
    stateVersion = "26.05";
  };

  programs.home-manager.enable = true;
}
