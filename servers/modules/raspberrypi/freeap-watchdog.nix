# Recover freeap0 when the RTL8822BU firmware hangs (rtw88_8822bu).
#
# 2026-12-03: kernel logged "error beacon valid" and "failed to download drv rsvd page",
# then repeated "failed to get tx report from firmware". Clients still associated, but
# freeap0 carried no data until the driver was reloaded by hand.
#
# freeap-fw-watch follows the kernel journal (journalctl -k -f). Beacon and rsvd-page
# errors start recovery immediately. Tx-report errors start it only after a short burst.
# freeap-fw-recover runs the manual sequence, checks that freeap0 is UP and hostapd
# reports AP-ENABLED, then posts a short Japanese note with the existing Discord
# WEBHOOK (/etc/freeap-notify.env). A cooldown stops a recovery loop; inside it,
# one quick retry is allowed when the adapter hangs again right after recovery.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.freeap.firmwareWatchdog;

  freeapFwWatchScript = pkgs.writeShellScript "freeap-fw-watch" (
    builtins.readFile ./scripts/freeap-fw-watch.sh
  );

  freeapFwRecoverScript = pkgs.writeShellScript "freeap-fw-recover" (
    builtins.readFile ./scripts/freeap-fw-recover.sh
  );

  freeapFwWatchEnv = {
    FREEAP_FW_COOLDOWN = toString cfg.cooldownSeconds;
    FREEAP_FW_QUICK_RETRY = toString cfg.quickRetrySeconds;
    FREEAP_FW_BURST = toString cfg.txReportBurstCount;
    FREEAP_FW_WINDOW = toString cfg.txReportWindowSeconds;
    FREEAP_FW_IFACE = "freeap0";
    FREEAP_FW_DRIVER = "rtw88_8822bu";
    FREEAP_FW_STATE = "/run/freeap-fw-watch";
    FREEAP_FW_NOTIFY_ENV = "/etc/freeap-notify.env";
  };
in
{
  options.services.freeap.firmwareWatchdog = {
    enable = lib.mkEnableOption "rtw88_8822bu firmware-hang recovery for FreeWiFi";

    cooldownSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600;
      description = "Minimum seconds between automatic recoveries (about 10 minutes).";
    };

    quickRetrySeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 30;
      description = ''
        If the adapter hangs again inside the cooldown, allow one extra recovery
        once this many seconds have passed since the last one (0 disables it).
        2026-12-04 12:47: the adapter hung again about 20 seconds after a
        successful recovery, and the cooldown blocked the second recovery.
      '';
    };

    txReportBurstCount = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = ''
        How many kernel lines containing "failed to get tx report from firmware"
        must fall inside txReportWindowSeconds before recovery. Fewer are ignored.
      '';
    };

    txReportWindowSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 120;
      description = "Window in seconds for counting tx-report firmware failures.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Cooldown stamp lives here (not RuntimeDirectory) so it outlives the oneshot.
    systemd.tmpfiles.rules = [ "d /run/freeap-fw-watch 0755 root root -" ];

    # journalctl -k -f. Beacon / rsvd-page errors start recovery immediately.
    # "failed to get tx report from firmware" starts it only on a short burst.
    systemd.services.freeap-fw-watch = {
      description = "Watch kernel log for rtw88_8822bu firmware hangs";
      wantedBy = [ "multi-user.target" ];
      after = [
        "systemd-journald.service"
        "systemd-tmpfiles-setup.service"
      ];
      path = with pkgs; [
        coreutils
        systemd
        util-linux
      ];
      environment = freeapFwWatchEnv;
      serviceConfig = {
        Type = "simple";
        ExecStart = freeapFwWatchScript;
        Restart = "always";
        RestartSec = 5;
      };
    };

    # Manual sequence from 2026-12-03, then check freeap0 UP and AP-ENABLED.
    # Not started at boot; freeap-fw-watch starts it. Discord uses the existing
    # WEBHOOK in /etc/freeap-notify.env (raspberrypi-freeap-notify-env.age).
    systemd.services.freeap-fw-recover = {
      description = "Reload rtw88_8822bu and restart FreeWiFi after a firmware hang";
      # pkgs.kmod's modprobe searches /run/booted-system/kernel-modules.
      # NixOS no longer ships config.system.sbin.modprobe.
      path = [
        pkgs.coreutils
        pkgs.curl
        pkgs.gnugrep
        pkgs.iproute2
        pkgs.jq
        pkgs.kmod
        pkgs.systemd
        pkgs.util-linux
      ];
      environment = freeapFwWatchEnv;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = freeapFwRecoverScript;
        TimeoutStartSec = 240;
      };
    };
  };
}
