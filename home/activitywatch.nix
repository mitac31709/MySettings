# ActivityWatch server + Wayland window/AFK watcher (awatcher) for Hyprland.
#
# Web UI: http://127.0.0.1:5600
# vaio / chromebook のデスクトップは Wayland（既定は Hyprland、任意で Niri）。
# 公式の aw-watcher-window は X11 専用なので、window と AFK の両方を
# nixpkgs の awatcher で置き換える。バケット名は公式と同じ
# aw-watcher-window_$HOSTNAME と aw-watcher-afk_$HOSTNAME。
#
# home-manager の services.activitywatch.watchers でユニットを作るが、
# 既定の activitywatch.target（default.target 配下）だと、user linger 有効時は
# ログイン前（WAYLAND_DISPLAY が無いとき）に起動してしまう。
# そのため WantedBy / After を graphical-session.target に上書きする。
{ pkgs, lib, ... }:

{
  home.packages = with pkgs; [
    activitywatch
    awatcher
  ];

  services.activitywatch = {
    enable = true;
    package = pkgs.activitywatch;
    # ユニット名は activitywatch-watcher-wayland（以前の手動ユニット名と互換）
    watchers.wayland = {
      package = pkgs.awatcher;
      executable = "awatcher";
    };
  };

  systemd.user.services.activitywatch-watcher-wayland = {
    Unit = {
      Description = "ActivityWatch Wayland window & AFK watcher (awatcher)";
      PartOf = [ "graphical-session.target" ];
      After = lib.mkForce [
        "graphical-session.target"
        "activitywatch.service"
      ];
      Requires = [ "activitywatch.service" ];
    };
    Service = {
      ExecStartPre = "${pkgs.coreutils}/bin/sleep 3";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = lib.mkForce [ "graphical-session.target" ];
  };
}
