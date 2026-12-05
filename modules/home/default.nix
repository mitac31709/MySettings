# Home Manager entry for mitac: identity + session/program imports.
#
# Files are grouped by role:
#   core/    shell, CLI programs, Neovim, secrets, flake tools
#   desktop/ Hyprland / Niri session, wallpaper, sounds, clipboard, device sharing
#   apps/    individual GUI apps (Meltype, JQuake, Vivaldi helpers, activity trackers)
#   agents/  AI agent tools (Cursor, Grok Bot, T3 Code, Hermes, local LLM, skills)
# The list below keeps the historical import order on purpose: list-valued
# options (home.packages, etc.) merge in import order, so reordering would
# change the generated profile.
_:

{
  imports = [
    ./core/flake-tools.nix
    ./agents/agent-skills.nix
    ./agents/local-llm.nix
    ./agents/hermes.nix
    ./core/secrets.nix
    ./core/shell.nix
    ./core/programs.nix
    ./desktop/startup-sound.nix
    ./apps/meltype.nix
    ./desktop/clipboard.nix
    ./agents/cursor.nix
    ./agents/grok-bot.nix
    ./agents/t3code.nix
    ./desktop/lan-mouse.nix
    ./desktop/rquickshare.nix
    ./desktop/taildrop.nix
    ./desktop/uniclipboard.nix
    ./apps/vivaldi-extensions-repair.nix
    ./apps/vivaldi-pwa-desktop.nix
    ./apps/jquake.nix
    ./desktop/capsomnia.nix
    ./desktop/power-save.nix
    ./apps/activitywatch.nix
    ./apps/whatpulse.nix
    ./desktop/hyprland.nix
    ./desktop/x-likes-wallpaper.nix
    ./desktop/ws10-dashboard.nix
    ./desktop/niri.nix
  ];

  home = {
    username = "mitac";
    homeDirectory = "/home/mitac";
    stateVersion = "26.05";
  };

  programs.home-manager.enable = true;
}
