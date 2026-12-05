# Raspberry Pi restic backup to Google Drive (`rclone:gdrive:restic/raspberrypi-home`),
# the same destination and the same tooling as ubuntu (servers/modules/ubuntu/backup.nix).
#
# Secrets: nothing new. It reuses the two agenix files ubuntu already uses
# (`restic-home-password.age`, `rclone-conf.age`); both are encrypted to the same
# master key that this Pi already decrypts with (/etc/agenix/master.key).
# The restic repository is a separate one (`raspberrypi-home`), only the password is shared.
#
# Designed to go easy on the SD card (writes are what wear it out; reads do not):
#   - The restic cache, the rclone.conf copy, and the database dump all live in
#     /run/restic-backups-raspberrypi (tmpfs, RAM). Nothing is written to the SD card.
#   - Runs once a day at low priority (Nice 19, idle I/O class), so it does not
#     compete with lecture-recorder or the FreeWiFi access point.
#   - Skips regenerable bulk data (caches, node_modules, SDKMAN, ntopng flow data).
#
# What is included (only paths that exist are passed to restic):
#   /etc/lecture-recorder   timetable.yaml (timetable.env is a link into agenix)
#   /etc/ssh                SSH host keys (so the Pi keeps its identity after a rebuild)
#   /var/lib/lecrec         lecture recorder state (upload key is a link into agenix)
#   /var/lib/redis          ntopng settings and users (ntopng keeps its preferences in Redis)
#   /var/lib/tailscale      Tailscale node identity
#   /var/lib/NetworkManager, /var/lib/dnsmasq, /var/lib/nixos (uid/gid map),
#   /var/lib/campus-apload, /var/lib/freeap-notify
#   /home/mitac, /home/shimesaba, /home/grokbot
#   a pg_dumpall of PostgreSQL 17 (the shimesaba dev database), written to RAM first,
#   only when PostgreSQL is enabled (it is tied to mitac.server.features.shimesaba).
#   When PostgreSQL is off, /var/lib/postgresql is copied instead if it still exists
#   (a stopped cluster is safe to copy; a running one is not).
# NOT included: /var/lib/ntopng (flow data is on tmpfs, size 1G, and is cleared on
# every reboot; about 1.1G may still sit unused on the SD card under the mount),
# the live /var/lib/postgresql files when PostgreSQL is running (the dump is used
# instead), /etc/agenix/master.key (kept in Bitwarden).
#
# Manual use on the Pi (as root):
#   systemctl start restic-backups-raspberrypi        # run now
#   journalctl -u restic-backups-raspberrypi -f       # follow
{
  config,
  lib,
  pkgs,
  ...
}:

let
  secretsDir = ../../secrets;
  hasSecrets =
    builtins.pathExists (secretsDir + "/restic-home-password.age")
    && builtins.pathExists (secretsDir + "/rclone-conf.age");

  name = "raspberrypi";
  unit = "restic-backups-${name}";
  runDir = "/run/${unit}";
  dumpDir = "${runDir}/db";
  dumpFile = "${dumpDir}/postgresql-all.sql.gz";

  passwordFile = config.age.secrets."restic-home-password".path;
  agenixRcloneConf = config.age.secrets."rclone-conf".path;
  runtimeRcloneConf = "${runDir}/rclone.conf";

  pgPort = toString config.services.postgresql.settings.port;
  pgDump = pkgs.writeShellScript "dump-pg-all" ''
    set -uo pipefail
    ${pkgs.coreutils}/bin/install -d -m 0700 ${dumpDir}
    tmp=${dumpFile}.tmp
    if ${pkgs.util-linux}/bin/runuser -u postgres -- \
        ${config.services.postgresql.package}/bin/pg_dumpall -p ${pgPort} --clean --if-exists \
        | ${pkgs.gzip}/bin/gzip -c > "$tmp" && [ -s "$tmp" ]; then
      ${pkgs.coreutils}/bin/chmod 0600 "$tmp"
      ${pkgs.coreutils}/bin/mv -f "$tmp" ${dumpFile}
      echo "dump-pg-all: wrote ${dumpFile}"
    else
      # Do not let a database problem stop the backup of everything else.
      rm -f "$tmp"
      echo "dump-pg-all: FAILED (PostgreSQL dump skipped; the rest is still backed up)" >&2
    fi
  '';

  # Print the paths that exist right now. restic fails the whole run on a missing path.
  includePaths = pkgs.writeShellScript "backup-include-paths" ''
    for p in \
      /etc/lecture-recorder /etc/ssh \
      /var/lib/lecrec /var/lib/redis /var/lib/tailscale /var/lib/NetworkManager \
      /var/lib/dnsmasq /var/lib/nixos /var/lib/campus-apload /var/lib/freeap-notify \
      /home/mitac /home/shimesaba /home/grokbot \
      ${dumpDir}${lib.optionalString (!config.services.postgresql.enable) " /var/lib/postgresql"}; do
      [ -e "$p" ] && echo "$p"
    done
  '';
in
lib.mkIf (config.mitac.server.features.backup && hasSecrets) {
  age.secrets = {
    "restic-home-password" = {
      file = secretsDir + "/restic-home-password.age";
      owner = "root";
      group = "root";
      mode = "0400";
    };
    "rclone-conf" = {
      file = secretsDir + "/rclone-conf.age";
      owner = "root";
      group = "root";
      mode = "0400";
    };
  };

  environment.systemPackages = [
    pkgs.restic
    pkgs.rclone
  ];

  services.restic.backups.${name} = {
    user = "root";
    repository = "rclone:gdrive:restic/${config.networking.hostName}-home";
    inherit passwordFile;
    rcloneConfigFile = runtimeRcloneConf;
    createWrapper = false;
    initialize = true;
    paths = [ ];
    dynamicFilesFrom = "${includePaths}";
    exclude = [
      "/home/*/.cache"
      "/home/*/.npm"
      "/home/*/.sdkman"
      "/home/*/.local/share/Trash"
      "/home/*/.bash_history"
      "/home/*/.config/rclone/rclone.conf"
      "/home/*/.config/chromium/**/Cache"
      "/home/*/.config/chromium/**/Code Cache"
      "/home/*/.config/chromium/**/GPUCache"
      "**/node_modules"
    ];
    pruneOpts = [
      "--keep-daily 7"
      "--keep-weekly 5"
      "--keep-monthly 12"
    ];
    backupPrepareCommand = ''
      ${pkgs.coreutils}/bin/install -m 0600 ${lib.escapeShellArg agenixRcloneConf} ${lib.escapeShellArg runtimeRcloneConf}
    ''
    + lib.optionalString config.services.postgresql.enable ''
      ${pgDump}
    '';
    timerConfig = {
      OnCalendar = "*-*-* 04:30:00";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  systemd.services.${unit} = {
    path = [ pkgs.rclone ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # Keep the restic cache in RAM (the module's default is /var/cache on the SD card).
    environment.RESTIC_CACHE_DIR = lib.mkForce "${runDir}/cache";
    serviceConfig = {
      Nice = 19;
      IOSchedulingClass = "idle";
      CPUSchedulingPolicy = "idle";
    };
  };
}
