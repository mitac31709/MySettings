# galleria WebMirror layer: Linux/NixOS port of the Windows resident tasks
# `WebMirror-HTTP-8080` (C:\Users\Mitac\.webmirror\server.py) and
# `WebMirror-Resume-Download` (D:\Web\_tools\fetch-new.ps1).
#
# Gated on `flakeTarget == "galleria"` (see galleria.nix): no effect on
# chromebook/vaio. Credentials stay out of Git / Nix store: place one
# `user:password` line (mode 0600) in `~/.config/webmirror/basic_auth`;
# the server fails closed if missing or malformed.
{
  config,
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  webmirror = pkgs.callPackage ../../../pkgs/webmirror { };
  webRoot = "/mnt/data-d/Web";
  credFile = "${config.xdg.configHome}/webmirror/basic_auth";
  logFile = "${config.xdg.stateHome}/webmirror/access.log";
in
lib.mkIf (flakeTarget == "galleria") {
  home.packages = [
    webmirror
    pkgs.httrack
  ];

  # Read-only HTTP mirror server (port 8080, Basic Auth fail-closed).
  # Starts automatically once Disk 1 (D:) is mounted at /mnt/data-d and
  # `~/.config/webmirror/basic_auth` exists.
  systemd.user.services.webmirror = {
    Unit = {
      Description = "WebMirror read-only HTTP server (port 8080, Basic Auth)";
      After = [ "network-online.target" ];
      ConditionPathIsDirectory = webRoot;
      ConditionPathExists = credFile;
    };
    Service = {
      Type = "simple";
      Environment = [
        "WEBMIRROR_ROOT=${webRoot}"
        "WEBMIRROR_CRED_FILE=${credFile}"
        "WEBMIRROR_LOG_FILE=${logFile}"
        "WEBMIRROR_BIND=0.0.0.0"
        "WEBMIRROR_PORT=8080"
      ];
      ExecStart = "${webmirror}/bin/webmirror-server";
      Restart = "on-failure";
      RestartSec = 60;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # Safety-net downloader resume matching Windows `WebMirror-Resume-Download`
  # (daily 01:00 + 3 min after boot, honours 20:00-01:00 quiet hours, exits
  # cleanly when another worker holds the lock or nothing remains to fetch).
  systemd.user.services.webmirror-resume = {
    Unit = {
      Description = "WebMirror HTTrack resume safety-net";
      After = [ "network-online.target" ];
      ConditionPathIsDirectory = "${webRoot}/subs/hts-cache";
      ConditionPathExists = "${webRoot}/_tools/urls.txt";
    };
    Service = {
      Type = "oneshot";
      Environment = [ "WEBMIRROR_ROOT=${webRoot}" ];
      ExecStart = "${webmirror}/bin/webmirror-fetch --list-file ${webRoot}/_tools/urls.txt --resume-if-needed";
      TimeoutStartSec = "1h";
    };
  };

  systemd.user.timers.webmirror-resume = {
    Unit.Description = "Daily 01:00 + boot+3m WebMirror HTTrack resume check";
    Timer = {
      OnCalendar = "*-*-* 01:00:00";
      OnStartupSec = "3m";
      Persistent = false;
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
