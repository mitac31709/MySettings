# Settings every server host shares (ubuntu and raspberrypi).
# Host-specific modules live in modules/<host>/; put a setting here only when
# both hosts want exactly the same value.
{ config, ... }:

{
  time.timeZone = "Asia/Tokyo";

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  environment.shellAliases = {
    generations = "nixos-rebuild list-generations";
    rebuild = "sudo nixos-rebuild switch --flake /home/mitac/MySettings/servers#${config.networking.hostName}";
  };
}
