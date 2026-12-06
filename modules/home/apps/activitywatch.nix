# ActivityWatch server + Wayland window/AFK watcher (awatcher) for Hyprland.
#
# Web UI: http://127.0.0.1:5600
# vaio / chromebook のデスクトップは Wayland（既定は Hyprland）。
# 公式の aw-watcher-window は X11 専用なので、window と AFK の両方を
# nixpkgs の awatcher で置き換える。バケット名は公式と同じ
# aw-watcher-window_$HOSTNAME と aw-watcher-afk_$HOSTNAME。
#
# home-manager の services.activitywatch.watchers でユニットを作るが、
# 既定の activitywatch.target（default.target 配下）だと、user linger 有効時は
# ログイン前（WAYLAND_DISPLAY が無いとき）に起動してしまう。
# そのため WantedBy / After を graphical-session.target に上書きする。
# aw-server の準備待ちは固定の sleep ではなく、:5600 を最大 15 秒ポーリングする。
{
  pkgs,
  lib,
  osConfig,
  ...
}:

let
  waitAwServer = pkgs.writeShellScript "wait-aw-server" ''
    for _ in $(${pkgs.coreutils}/bin/seq 1 30); do
      if ${pkgs.curl}/bin/curl -fsS --max-time 1 -o /dev/null http://127.0.0.1:5600/api/0/info 2>/dev/null; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 0.5
    done
    echo "wait-aw-server: aw-server did not become ready within 15s" >&2
    exit 1
  '';
in
lib.mkIf osConfig.mitac.features.activitywatch {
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
      Description = lib.mkForce "ActivityWatch Wayland window & AFK watcher (awatcher)";
      PartOf = [ "graphical-session.target" ];
      After = lib.mkForce [
        "graphical-session.target"
        "activitywatch.service"
      ];
      Requires = [ "activitywatch.service" ];
    };
    Service = {
      ExecStartPre = "${waitAwServer}";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = lib.mkForce [ "graphical-session.target" ];
  };
}
