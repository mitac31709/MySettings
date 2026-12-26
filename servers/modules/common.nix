# Settings every server host shares (gmktek and raspberrypi).
# Host-specific modules live in modules/<host>/; put a setting here only when
# both hosts want exactly the same value.
{
  config,
  lib,
  pkgs,
  ...
}:

{
  imports = [ ./features.nix ];

  time.timeZone = "Asia/Tokyo";

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    trusted-users = [
      "root"
      "@wheel"
    ];
  };

  environment.systemPackages = with pkgs; [
    jq
    ripgrep
  ];

  users.users.mitac.openssh.authorizedKeys.keyFiles =
    lib.optional (builtins.pathExists ../secrets/vaio-id-ed25519.pub) ../secrets/vaio-id-ed25519.pub;

  environment.shellAliases = {
    generations = "nixos-rebuild list-generations";
    rebuild = "sudo nixos-rebuild switch --flake /home/mitac/MySettings/servers#${config.networking.hostName}";
  };

  # Store housekeeping, same policy as the desktop hosts: drop generations
  # older than 14 days and collect garbage weekly (Persistent catches up after
  # downtime); deduplicate the store weekly instead of on every build.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    persistent = true;
    options = "--delete-older-than 14d";
  };
  nix.optimise = {
    automatic = true;
    dates = [ "weekly" ];
  };

  # Compressed swap in RAM, tried before the disk/SD swapfile (priority 100 > -2).
  # The swapfile stays as an overflow, so nothing that fits today stops fitting.
  zramSwap = {
    enable = lib.mkDefault true;
    algorithm = "zstd";
    memoryPercent = lib.mkDefault 25;
    priority = 100;
  };
}
