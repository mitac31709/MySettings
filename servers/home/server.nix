# Self-contained headless Home Manager profile for server hosts (`servers/`).
# Intentionally shares nothing with desktop `home/` modules.
{
  config,
  lib,
  pkgs,
  flakeTarget ? "ubuntu",
  osConfig ? null,
  ...
}:
let
  ageSecrets = if osConfig != null then (osConfig.age.secrets or { }) else { };
  hasGhHostsSecret = ageSecrets ? "gh-hosts.yml";
  serverFlakeDir = "/home/mitac/MySettings/servers";
in
{
  home.username = "mitac";
  home.homeDirectory = "/home/mitac";
  home.stateVersion = "26.05";

  programs.home-manager.enable = true;

  # Preserve Ubuntu server PATH additions (Hermes wrappers, uv, ~/bin scripts).
  home.sessionPath = [
    "$HOME/bin"
    "$HOME/.local/bin"
  ];

  xdg.configFile = lib.mkIf hasGhHostsSecret {
    "gh/hosts.yml".source = config.lib.file.mkOutOfStoreSymlink ageSecrets."gh-hosts.yml".path;
  };

  programs.git = {
    enable = true;
    settings.user = {
      name = "mitac";
      email = "mitac31709@gmail.com";
    };
  };

  # Wires `gh auth git-credential` into git config (matching existing ~/.gitconfig).
  programs.gh = {
    enable = true;
    settings.git_protocol = "https";
  };

  programs.bash = {
    enable = true;
    historySize = 20000;
    historyFileSize = 20000;
    shellAliases = {
      ll = "ls -la";
      bcat = "bat";
      batcat = "bat";
      generations = "nixos-rebuild list-generations";
    };
    initExtra = ''
      # Share history across interactive shells (ported from Ubuntu ~/.bashrc).
      shopt -s histappend
      share_history() {
        history -a
        history -c
        history -r
      }
      PROMPT_COMMAND="share_history''${PROMPT_COMMAND:+; $PROMPT_COMMAND}"

      rebuild() {
        local defaultTarget=${lib.escapeShellArg flakeTarget}
        local target="''${1:-$defaultTarget}"
        local flakeUri=${lib.escapeShellArg serverFlakeDir}"#$target"
        sudo -v || return $?
        if command -v nom >/dev/null 2>&1; then
          sudo nixos-rebuild switch --flake "$flakeUri" |& nom
          return "''${PIPESTATUS[0]}"
        fi
        sudo nixos-rebuild switch --flake "$flakeUri"
      }

      nix-eval-low() {
        nice -n 19 ionice -c3 nix eval "$@"
      }
    '';
  };

  home.packages = with pkgs; [
    nix-output-monitor
  ];
}
