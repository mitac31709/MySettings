# On/off switches for optional server parts. Every switch defaults to true,
# which is today's behavior. Turn one off in hosts/<name>/default.nix, e.g.
# `mitac.server.features.shimesaba = false;`. A switch only stops the service
# and its packages; data under /var/lib stays on disk.
{ lib, ... }:

let
  feature =
    description:
    lib.mkOption {
      type = lib.types.bool;
      default = true;
      inherit description;
    };
in
{
  options.mitac.server.features = {
    # raspberrypi
    shimesaba = feature "Pi: shimesaba dev environment (code-server on :8080, PostgreSQL 17, Drogon build tools).";
    monitoring = feature "Pi: ntopng traffic monitor with its Redis, and the iperf3 server on :5201.";
    campusApload = feature "Pi: campus AP load logger and daily report.";
    backup = feature "Pi: daily restic backup of the Pi's important data to Google Drive (same destination as ubuntu; needs the agenix files restic-home-password and rclone-conf).";
    lecture = feature "Pi: lecture-recorder (USB camera audio) and lecture-upload to ubuntu.";
  };
}
