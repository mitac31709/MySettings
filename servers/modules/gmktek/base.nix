# Base system for host `gmktek`: limine boot, btrfs scrub, journald cap, user, git, tailscale.
# Intentionally decoupled from the desktop flake (`../../../modules/nixos/*`).
{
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

  users.users.mitac = {
    isNormalUser = true;
    description = "mitac";
    linger = true;
    extraGroups = [
      "wheel"
      "systemd-journal"
    ];
  };

  security.sudo.wheelNeedsPassword = false;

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

  # Flags are set in network.nix (which also overrides extraSetFlags).
  services.tailscale.enable = true;

  hardware.enableRedistributableFirmware = true;
}
