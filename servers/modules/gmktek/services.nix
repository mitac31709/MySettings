# Declarative systemd units for host `gmktek` (migrated from ad-hoc ~/.config/systemd/user/).
#
# Excludes:
#   - `t3code.service` (self-managed by T3 Code)
#   - `colab-inkling-proxy.service` (managed by `opencode.nix`)
{
  lib,
  pkgs,
  ...
}:
let
  user = "mitac";
  group = "users";
  homeDir = "/home/${user}";
in
{
  environment.systemPackages = [ pkgs.cloudflared ];

  systemd.services = {
    # --- Teiki stack ---

    teiki = {
      description = "Teiki-Test Go app (local origin for study.nittc.jp)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/repos/Teiki-Test/app/backend/bin/teiki";
      serviceConfig = {
        User = user;
        Group = group;
        Environment = [ "HOME=${homeDir}" ];
        EnvironmentFile = "${homeDir}/.config/teiki/teiki.env";
        WorkingDirectory = "${homeDir}/repos/Teiki-Test";
        ExecStart = "${homeDir}/repos/Teiki-Test/app/backend/bin/teiki serve --addr :8082 --repo . --data ./data --auth cloudflare";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    teiki-livenote = {
      description = "Teiki LiveNote backend (FastAPI/WS -> Go proxy on :8082)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/repos/Teiki-Test/app/livenote/.venv/bin/uvicorn";
      serviceConfig = {
        User = user;
        Group = group;
        Environment = [ "HOME=${homeDir}" ];
        WorkingDirectory = "${homeDir}/repos/Teiki-Test/app/livenote";
        ExecStart = "${homeDir}/repos/Teiki-Test/app/livenote/.venv/bin/uvicorn app.main:app --host 127.0.0.1 --port 8000";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    cloudflared-teiki = {
      description = "Cloudflare Tunnel teiki-study (study.nittc.jp -> localhost:8082)";
      after = [
        "network-online.target"
        "teiki.service"
      ];
      wants = [
        "network-online.target"
        "teiki.service"
      ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/.cloudflared/config.yml";
      serviceConfig = {
        User = user;
        Group = group;
        Environment = [ "HOME=${homeDir}" ];
        ExecStart = "${lib.getExe pkgs.cloudflared} tunnel --config ${homeDir}/.cloudflared/config.yml run";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    # --- Lecture stack ---

    lecture-taildrop = {
      description = "Receive Taildrop files from phone/PC into ~/lectures/drop";
      after = [
        "network-online.target"
        "tailscaled.service"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/lectures/drop";
      serviceConfig = {
        Type = "simple";
        User = user;
        Group = group;
        Environment = [ "HOME=${homeDir}" ];
        ExecStart = "${lib.getExe pkgs.tailscale} file get --loop --verbose ${homeDir}/lectures/drop";
        Restart = "always";
        RestartSec = 10;
      };
    };

    lecture-drop = {
      description = "Convert dropped phone/PC recordings into lecture inbox";
      unitConfig.ConditionPathExists = "${homeDir}/lectures/bin/lecture-drop.py";
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        Environment = [ "HOME=${homeDir}" ];
        ExecStart = "${lib.getExe pkgs.python3} ${homeDir}/lectures/bin/lecture-drop.py";
        Nice = 10;
      };
    };

    lecture-relay = {
      description = "Lecture voice relay (Raspberry Pi TCP Opus -> Discord VC, siesta bot)";
      after = [
        "network-online.target"
        "tailscaled.service"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/lecture-relay/relay.py";
      serviceConfig = {
        Type = "simple";
        User = user;
        Group = group;
        WorkingDirectory = "${homeDir}/lecture-relay";
        Environment = [
          "HOME=${homeDir}"
          "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
        ];
        ExecStart = "${homeDir}/lecture-relay/.venv/bin/python ${homeDir}/lecture-relay/relay.py";
        Restart = "always";
        RestartSec = 5;
      };
    };

    # --- Dosei stack ---

    dosei-collect = {
      description = "動静: facts 収集（当日分）";
      unitConfig.ConditionPathExists = "${homeDir}/dosei/bin/collect.py";
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        Nice = 10;
        Environment = [ "HOME=${homeDir}" ];
        ExecStart = "${homeDir}/dosei/.venv/bin/python ${homeDir}/dosei/bin/collect.py";
        StandardOutput = "append:${homeDir}/dosei/logs/collect.log";
        StandardError = "append:${homeDir}/dosei/logs/collect.log";
      };
    };

    dosei-generate = {
      description = "動静: 当日の原稿 ~/dosei/YYYY-MM-DD.md を作る";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/dosei/bin/generate.sh";
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        Nice = 5;
        Environment = [
          "HOME=${homeDir}"
          "PATH=${homeDir}/.local/bin:/run/current-system/sw/bin"
        ];
        ExecStart = "${homeDir}/dosei/bin/generate.sh";
      };
    };

    dosei-wake-notify = {
      description = "動静: Garmin Personal API で起床を見て1回通知する";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/dosei/bin/wake-notify.py";
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        Nice = 10;
        Environment = [
          "HOME=${homeDir}"
          "PATH=${homeDir}/.local/bin:/run/current-system/sw/bin"
          "DOSEI_WAKE_DRY_RUN=false"
        ];
        ExecStart = "${homeDir}/dosei/.venv/bin/python ${homeDir}/dosei/bin/wake-notify.py";
        StandardOutput = "append:${homeDir}/dosei/logs/wake-notify.log";
        StandardError = "append:${homeDir}/dosei/logs/wake-notify.log";
      };
    };

    # --- WebMirror / SNS / Sync stack ---

    webmirror = {
      description = "WebMirror static site (Basic auth, :8080)";
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/webmirror/server.py";
      path = [
        pkgs.httrack
        pkgs.usque
      ];
      serviceConfig = {
        User = user;
        Group = group;
        WorkingDirectory = "${homeDir}/webmirror";
        Environment = [
          "HOME=${homeDir}"
          "WEBMIRROR_WEB_ROOT=${homeDir}/webmirror/Web"
        ];
        ExecStart = "${homeDir}/webmirror/.venv/bin/python ${homeDir}/webmirror/server.py";
        Restart = "on-failure";
        RestartSec = 10;
      };
    };

    webmirror-mcp = {
      description = "WebMirror MCP server (127.0.0.1:8081)";
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/webmirror/mcp_server.py";
      serviceConfig = {
        User = user;
        Group = group;
        WorkingDirectory = "${homeDir}/webmirror";
        Environment = [
          "HOME=${homeDir}"
          "WEBMIRROR_WEB_ROOT=${homeDir}/webmirror/Web"
        ];
        ExecStart = "${homeDir}/webmirror/.venv/bin/python ${homeDir}/webmirror/mcp_server.py";
        Restart = "on-failure";
        RestartSec = 10;
      };
    };

    webmirror-resume = {
      description = "WebMirror daily resume download (01:00)";
      unitConfig.ConditionPathExists = "${homeDir}/webmirror/fetch_new.py";
      path = [
        pkgs.httrack
        pkgs.usque
      ];
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        WorkingDirectory = "${homeDir}/webmirror";
        Environment = [
          "HOME=${homeDir}"
          "WEBMIRROR_WEB_ROOT=${homeDir}/webmirror/Web"
        ];
        ExecStart = "${homeDir}/webmirror/.venv/bin/python ${homeDir}/webmirror/fetch_new.py --resume-if-needed --wait";
      };
    };

    twitter-likes-viewer = {
      description = "twitter-likejs-download viewer (:3847)";
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "${homeDir}/twitter-likejs/src/viewer/server.js";
      serviceConfig = {
        User = user;
        Group = group;
        WorkingDirectory = "${homeDir}/twitter-likejs";
        Environment = [ "HOME=${homeDir}" ];
        ExecStart = "${lib.getExe pkgs.nodejs} src/viewer/server.js --no-open";
        Restart = "on-failure";
        RestartSec = 10;
      };
    };

    line-calendar-sync = {
      description = "LINE family calendar -> Google Calendar sync (read-only on LINE)";
      unitConfig.ConditionPathExists = "${homeDir}/line-calendar-sync/src/sync.mjs";
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        WorkingDirectory = "${homeDir}/line-calendar-sync";
        Environment = [ "HOME=${homeDir}" ];
        ExecStart = "${lib.getExe pkgs.nodejs} ${homeDir}/line-calendar-sync/src/sync.mjs";
        TimeoutStartSec = 300;
        StandardOutput = "append:${homeDir}/line-calendar-sync/sync.log";
        StandardError = "append:${homeDir}/line-calendar-sync/sync.log";
      };
    };

    vivaldi-history-sync = {
      description = "Vivaldi history sync from galleria (light snapshot)";
      unitConfig.ConditionPathExists = "${homeDir}/vivaldi-history/sync.sh";
      path = [
        pkgs.bash
        pkgs.python3
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        Environment = [ "HOME=${homeDir}" ];
        ExecStart = "${homeDir}/vivaldi-history/sync.sh";
        TimeoutStartSec = 300;
      };
    };
  };

  systemd.timers = {
    lecture-drop = {
      description = "Fallback: check ~/lectures/drop every 5 minutes";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "5min";
        Unit = "lecture-drop.service";
      };
    };

    dosei-collect = {
      description = "動静: 30分ごとに facts 収集";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* *:05,35:00";
        Persistent = true;
      };
    };

    dosei-generate = {
      description = "動静: 毎日 22:50 に原稿作成";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 22:50:00 Asia/Tokyo";
        Persistent = false;
      };
    };

    dosei-wake-notify = {
      description = "動静: 毎朝 5:00–14:00 に5分おきに起床判定";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = [
          "*-*-* 05..13:00/5:00 Asia/Tokyo"
          "*-*-* 14:00:00 Asia/Tokyo"
        ];
        Persistent = true;
      };
    };

    line-calendar-sync = {
      description = "LINE family calendar -> Google Calendar sync every 15 min";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*:0/15";
        Persistent = true;
        RandomizedDelaySec = 30;
      };
    };

    vivaldi-history-sync = {
      description = "Hourly Vivaldi history sync from galleria";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        RandomizedDelaySec = 120;
        Persistent = true;
      };
    };

    webmirror-resume = {
      description = "WebMirror daily resume download (01:00 JST)";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 01:00:00 Asia/Tokyo";
        Persistent = true;
      };
    };
  };

  systemd.paths = {
    lecture-drop = {
      description = "Watch ~/lectures/drop for new recordings";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        PathChanged = "${homeDir}/lectures/drop";
        Unit = "lecture-drop.service";
      };
    };
  };

  systemd.user.services = {
    xvfb-bot = {
      description = "Virtual X11 display (:99) for bot desktop / Vivaldi Sync";
      wantedBy = [ "default.target" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.xvfb}/bin/Xvfb :99 -screen 0 1920x1080x24 -ac";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    vivaldi = {
      description = "Vivaldi Sync receiver on Bot Desktop Xvfb :99";
      after = [ "xvfb-bot.service" ];
      wants = [ "xvfb-bot.service" ];
      wantedBy = [ "default.target" ];
      serviceConfig = {
        Environment = [
          "DISPLAY=:99"
          "DBUS_SESSION_BUS_ADDRESS=unix:path=%t/bus"
        ];
        ExecStart = "${lib.getExe pkgs.vivaldi} --user-data-dir=%h/.config/vivaldi --no-first-run --no-default-browser-check --disable-gpu --remote-debugging-port=19222";
        Restart = "on-failure";
        RestartSec = 15;
      };
    };
  };
}
