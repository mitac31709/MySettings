# Apple iCloud Calendar (CalDAV) sync for Colorshell CenterWindow.
#
# Credentials are read from `/run/agenix/icloud-calendar-env` (or
# `~/.config/icloud-calendar/env`) in dotenv format:
#   ICLOUD_CALDAV_USERNAME="example@icloud.com"
#   ICLOUD_CALDAV_PASSWORD="xxxx-xxxx-xxxx-xxxx"
#
# Syncs read-only from iCloud CalDAV via `vdirsyncer` into
# `~/.cache/icloud-calendar/calendars/` and exports expanded events into
# `$XDG_RUNTIME_DIR/icloud-calendar-events.json` for Colorshell.
{
  lib,
  pkgs,
  ...
}:

let
  pythonEnv = pkgs.python3.withPackages (ps: [
    ps.icalendar
    ps.recurring-ical-events
  ]);

  icloudCalendarSync = pkgs.writeShellApplication {
    name = "icloud-calendar-sync";
    runtimeInputs = [
      pkgs.vdirsyncer
      pkgs.coreutils
    ];
    text = ''
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      export VDIRSYNCER_BIN=${lib.getExe pkgs.vdirsyncer}
      exec ${pythonEnv}/bin/python3 ${./icloud-calendar-sync.py} "$@"
    '';
  };
in
{
  options.mitac.icloudCalendar.package = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    default = icloudCalendarSync;
    description = "Sync Apple iCloud CalDAV calendars and export JSON for Colorshell.";
  };

  config = {
    home.packages = [
      icloudCalendarSync
    ];

    systemd.user.services.icloud-calendar-sync = {
      Unit = {
        Description = "Sync Apple iCloud Calendar (CalDAV) for Colorshell";
        After = [
          "graphical-session.target"
          "network-online.target"
        ];
        # Skip timer runs with zero overhead when no credentials file is configured.
        ConditionPathExists = [
          "|/run/agenix/icloud-calendar-env"
          "|%h/.config/icloud-calendar/env"
        ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${lib.getExe icloudCalendarSync}";
      };
    };

    systemd.user.timers.icloud-calendar-sync = {
      Unit = {
        Description = "Periodic Apple iCloud Calendar sync for Colorshell";
        PartOf = [ "graphical-session.target" ];
      };
      Timer = {
        OnStartupSec = "25s";
        OnUnitActiveSec = "15min";
        Persistent = true;
      };
      Install = {
        WantedBy = [ "graphical-session.target" ];
      };
    };
  };
}
