# Shared NixOS base for headless server hosts in `servers/`.
# Intentionally decoupled from the desktop flake (`../modules/nixos/*`).
{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ./secrets.nix
  ];

  boot.loader.limine = {
    enable = true;
    efiSupport = true;
    maxGenerations = 10;
  };
  boot.loader.efi.canTouchEfiVariables = true;

  services.btrfs.autoScrub = {
    enable = true;
    interval = "monthly";
  };

  services.journald.settings.Journal = {
    SystemMaxUse = "1G";
    RuntimeMaxUse = "100M";
  };

  time.timeZone = "Asia/Tokyo";

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  users.users.mitac = {
    isNormalUser = true;
    description = "mitac";
    linger = true;
    extraGroups = [
      "wheel"
      "systemd-journal"
    ];
  };

  # Preserve Ubuntu PATH additions (~/bin scripts, ~/.local/bin for uv/Hermes).
  environment.localBinInPath = true;
  environment.extraInit = ''export PATH="$HOME/bin:$PATH"'';

  programs.git = {
    enable = true;
    config = {
      user = {
        name = "mitac";
        email = "mitac31709@gmail.com";
      };
      credential."https://github.com".helper = "!${lib.getExe pkgs.gh} auth git-credential";
      credential."https://gist.github.com".helper = "!${lib.getExe pkgs.gh} auth git-credential";
    };
  };

  environment.shellAliases = {
    ll = "ls -la";
    batcat = "bat";
    generations = "nixos-rebuild list-generations";
    rebuild = "sudo nixos-rebuild switch --flake /home/mitac/MySettings/servers#${config.networking.hostName}";
  };

  programs.bash.interactiveShellInit = ''
    HISTSIZE=20000
    HISTFILESIZE=20000
    shopt -s histappend
    PROMPT_COMMAND="history -a; history -c; history -r''${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
  '';

  environment.systemPackages = with pkgs; [
    vim
    wget
    curl
  ];

  services.tailscale = {
    enable = true;
    extraSetFlags = lib.mkDefault [ "--operator=mitac" ];
  };

  hardware.enableRedistributableFirmware = true;
}
