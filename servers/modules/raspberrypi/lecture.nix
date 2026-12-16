# Lecture audio recording (USB document camera `hw:CARD=Camera,DEV=0`)
# and rsync upload to gmktek (`DEST=mitac@100.124.196.22:`, restricted key on gmktek).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  lecturePython = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);

  hasTimetableEnv = config.age.secrets ? "raspberrypi-lecture-timetable-env";
  timetableEnvFile =
    if hasTimetableEnv then
      "-${config.age.secrets."raspberrypi-lecture-timetable-env".path}"
    else
      "-/etc/lecture-recorder/timetable.env";

  hasUploadKey = config.age.secrets ? "raspberrypi-lecture-upload-key";
  uploadKeyPath =
    if hasUploadKey then config.age.secrets."raspberrypi-lecture-upload-key".path else null;

  # Known hosts file for `/var/lib/lecrec/.ssh/known_hosts` (matches `KNOWN_HOSTS=` in /etc/lecture-recorder/upload.conf).
  ubuntuKnownHosts = pkgs.writeText "lecrec-known-hosts" ''
    100.124.196.22 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHSTbPRFFlZw/Lc0o4CPsaSZpFNnP2/+B67QuwcWkSEH
    100.124.196.22 ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBOy8Dq6p16YoLs701NKMCp3p9vWeWyn+t97uJMTOdcH+K/qIRPxlY5mjCgDJK4Vxt3Fgap6tZZldbRCGECDGfTA=
  '';

  # Recorder script is deployed declaratively from this repo
  # (`files/lecture-recorder/lecrec.py` -> `/etc/lecture-recorder/lecrec.py`),
  # including the optional live-stream sidecar (`stream.conf`, see
  # `load_stream_conf` in lecrec.py: PCM is tee'd to the ubuntu relay
  # while recording; the file recording stays primary).
  recorderScript = "/etc/lecture-recorder/lecrec.py";
in
lib.mkIf config.mitac.server.features.lecture {
  # Recorder script + live-stream sidecar config, deployed from this repo.
  environment.etc."lecture-recorder/lecrec.py" = {
    source = ./files/lecture-recorder/lecrec.py;
    mode = "0755";
  };
  environment.etc."lecture-recorder/stream.conf" = {
    source = ./files/lecture-recorder/stream.conf;
    mode = "0644";
  };
  environment.etc."lecture-recorder/streamer.py" = {
    source = ./files/lecture-recorder/streamer.py;
    mode = "0755";
  };

  # Live /etc/lecture-recorder/upload.conf uses:
  #   KEY=/var/lib/lecrec/.ssh/id_ed25519
  #   KNOWN_HOSTS=/var/lib/lecrec/.ssh/known_hosts
  #   DEST=mitac@100.124.196.22:
  # Both `/var/lib/lecrec/.ssh/id_ed25519` (`servers/secrets/raspberrypi-lecture-upload-key.age`)
  # and `/etc/lecture-recorder/timetable.env` (`servers/secrets/raspberrypi-lecture-timetable-env.age`)
  # are deployed declaratively via agenix (see `secrets.nix`).
  systemd.tmpfiles.rules = [
    "d /var/lib/lecrec 0750 lecrec lecrec -"
    "d /var/lib/lecrec/.ssh 0700 lecrec lecrec -"
    "d /etc/lecture-recorder 0755 root root -"
    "L+ /var/lib/lecrec/.ssh/known_hosts - - - - ${ubuntuKnownHosts}"
  ]
  ++ lib.optional hasUploadKey "L+ /var/lib/lecrec/.ssh/id_ed25519 - - - - ${uploadKeyPath}";

  # Runs every minute at :05 (`lecrec.py tick`) to record scheduled classes from the Sunplus USB Camera.
  # Matches live /etc/systemd/system/lecture-recorder.service & .timer.
  systemd.services.lecture-recorder = {
    description = "Lecture recorder tick (records the class in progress, per timetable-bot API / timetable.yaml)";
    after = [
      "sound.target"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    path = with pkgs; [
      alsa-utils
      coreutils
      ffmpeg
      lecturePython
    ];
    environment = {
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    };
    unitConfig = {
      ConditionPathExists = recorderScript;
    };
    serviceConfig = {
      Type = "oneshot";
      User = "lecrec";
      Group = "lecrec";
      SupplementaryGroups = [ "audio" ];
      EnvironmentFile = timetableEnvFile;
      ExecStart = "${lecturePython}/bin/python3 ${recorderScript} tick";
      KillMode = "mixed";
      TimeoutStopSec = 30;
      Nice = -5;
      IOSchedulingClass = "best-effort";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ "/var/lib/lecrec" ];
    };
  };

  systemd.timers.lecture-recorder = {
    description = "Check the lecture timetable every minute";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* *:*:05";
      AccuracySec = "1s";
      Persistent = false;
    };
  };

  # Always-on ambient streamer (`files/lecture-recorder/streamer.py`):
  # streams the mic to the ubuntu relay around the clock, except while
  # the recorder is capturing a class (the recorder's own tee streams
  # then; handover is via the `recording.active` lockfile in lecrec.py).
  systemd.services.lecture-stream = {
    description = "Lecture ambient live streamer (24/7 mic to ubuntu relay)";
    after = [
      "sound.target"
      "network-online.target"
      "tailscaled.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    path = with pkgs; [
      alsa-utils
      coreutils
      ffmpeg
    ];
    serviceConfig = {
      Type = "simple";
      User = "lecrec";
      Group = "lecrec";
      SupplementaryGroups = [ "audio" ];
      ExecStart = "${lecturePython}/bin/python3 /etc/lecture-recorder/streamer.py";
      Restart = "always";
      RestartSec = 5;
      Nice = 10;
      IOSchedulingClass = "best-effort";
      PrivateTmp = true;
    };
  };

  # Runs 3min after boot then every 10min (`lecrec.py upload`) as User=lecrec
  # to rsync recordings over Tailscale to gmktek (`DEST=mitac@100.124.196.22:`).
  systemd.services.lecture-upload = {
    description = "Upload recorded lectures to gmktek over Tailscale (retry queue)";
    after = [
      "network-online.target"
      "tailscaled.service"
    ];
    wants = [ "network-online.target" ];
    path = with pkgs; [
      bash
      coreutils
      openssh
      rsync
      lecturePython
    ];
    unitConfig = {
      ConditionPathExists = recorderScript;
    };
    serviceConfig = {
      Type = "oneshot";
      User = "lecrec";
      Group = "lecrec";
      ExecStart = "${lecturePython}/bin/python3 ${recorderScript} upload";
      Nice = 10;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ "/var/lib/lecrec" ];
    };
  };

  systemd.timers.lecture-upload = {
    description = "Retry lecture uploads every 10 minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "10min";
    };
  };
}
