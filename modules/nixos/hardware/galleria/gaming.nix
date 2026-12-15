# GALLERIA desktop gaming: Steam (enabled in core/default.nix) enhanced
# for the RTX 4070 SUPER, plus GameMode/gamescope and launchers.
{ pkgs, ... }:

{
  programs.steam = {
    remotePlay.openFirewall = true;
    localNetworkGameTransfers.openFirewall = true;
    gamescopeSession.enable = true;
    extraCompatPackages = [ pkgs.proton-ge-bin ];
  };

  programs.gamemode.enable = true;
  users.users.mitac.extraGroups = [ "gamemode" ];

  # `gamescope` is already provided by `programs.steam.gamescopeSession.enable`.
  environment.systemPackages = with pkgs; [
    mangohud
    protontricks
    winetricks
    umu-launcher
    protonplus
    heroic
    lutris
    modrinth-app
    osu-lazer-bin
  ];
}
