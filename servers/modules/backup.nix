# Headless server restic backup to Google Drive (`rclone:gdrive:restic/<host>-home`).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "mitac";
  unit = "restic-backups-home.service";
  repository = "rclone:gdrive:restic/${config.networking.hostName}-home";
  passwordFile = config.age.secrets."restic-home-password".path;
  agenixRcloneConf = config.age.secrets."rclone-conf".path;
  # Copy read-only agenix rclone.conf into systemd's RuntimeDirectory so rclone can refresh OAuth tokens.
  runtimeRcloneConf = "/run/restic-backups-home/rclone.conf";

  backupCmd = pkgs.writeShellScriptBin "backup" ''
    set -euo pipefail
    PATH="${
      lib.makeBinPath [
        pkgs.rclone
        pkgs.restic
        pkgs.systemd
        pkgs.coreutils
      ]
    }:/run/wrappers/bin:/run/current-system/sw/bin:$PATH"

    rclone_conf() {
      if [ -z "''${RCLONE_CONFIG:-}" ]; then
        local dst="''${XDG_RUNTIME_DIR:-/tmp}/backup-rclone-$(id -u).conf"
        install -m 0600 ${lib.escapeShellArg agenixRcloneConf} "$dst"
        export RCLONE_CONFIG="$dst"
      fi
    }

    case "''${1:-help}" in
      -h|--help|help)
        echo "Usage: backup {run|log|status|about|<restic-args...>}" ;;
      run|start)
        sudo systemctl start ${unit} && echo "started ${unit} (follow: backup log)" ;;
      log|logs)
        shift; exec journalctl -u ${unit} -f "$@" ;;
      status)
        systemctl status ${unit} restic-backups-home.timer --no-pager || true ;;
      about)
        shift; rclone_conf; exec rclone about gdrive: "$@" ;;
      *)
        export RESTIC_REPOSITORY="''${RESTIC_REPOSITORY:-${repository}}"
        export RESTIC_PASSWORD_FILE="''${RESTIC_PASSWORD_FILE:-${passwordFile}}"
        export RESTIC_CACHE_DIR="/var/cache/restic-backups-home"
        rclone_conf
        exec restic "$@" ;;
    esac
  '';
in
{
  environment.systemPackages = [
    pkgs.restic
    pkgs.rclone
    backupCmd
  ];

  services.restic.backups.home = {
    inherit user repository passwordFile;
    rcloneConfigFile = runtimeRcloneConf;
    createWrapper = false;
    paths = [ "/home/${user}" ];
    exclude = [
      "/home/${user}/.cache"
      "/home/${user}/**/node_modules"
      "/home/${user}/.npm"
      "/home/${user}/.bash_history"
      "/home/${user}/.config/gh/hosts.yml"
      "/home/${user}/.config/rclone/rclone.conf"
    ];
    initialize = true;
    pruneOpts = [
      "--keep-daily 7"
      "--keep-weekly 5"
      "--keep-monthly 12"
    ];
    backupPrepareCommand = ''
      ${pkgs.coreutils}/bin/install -m 0600 ${lib.escapeShellArg agenixRcloneConf} ${lib.escapeShellArg runtimeRcloneConf}
    '';
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  systemd.services.restic-backups-home.path = [ pkgs.rclone ];
}
