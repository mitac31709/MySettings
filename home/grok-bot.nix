# Grok Bot desktop agent: run as a background systemd user service so
# local-exec-daemon / user-computer-watch stay connected across the session.
#
# On Linux, Grok Bot has no headless/hidden flag and exits with status 0 when
# its last window is closed (`window-all-closed`). We park its window silently
# on Hyprland's `special:grokbot` workspace and use `Restart = "always"` so the
# background agent recovers if the window is closed (`systemctl --user stop
# grok-bot` still stops it cleanly).
{ pkgs, ... }:

{
  home.packages = [ pkgs.grok-bot ];

  systemd.user.services.grok-bot = {
    Unit = {
      Description = "Grok Bot desktop agent (background service)";
      PartOf = [ "graphical-session.target" ];
      BindsTo = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      StartLimitIntervalSec = 60;
      StartLimitBurst = 5;
    };
    Service = {
      Type = "simple";
      ExecStart = "${pkgs.grok-bot}/bin/grok-bot";
      Restart = "always";
      RestartSec = 5;
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };

  wayland.windowManager.hyprland.extraConfig = ''
    -- Grok Bot background service: open silently in special:grokbot without stealing focus.
    hl.window_rule({
      name = "grok-bot-background",
      match = { class = "^(grok-bot)$" },
      workspace = "special:grokbot silent",
    })
  '';
}
