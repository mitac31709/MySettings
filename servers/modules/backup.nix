# Headless server restic backup to Google Drive (`rclone:gdrive:restic/<host>-home`).
# Self-contained for `servers/` (no desktop notifications, waybar panel, or
# desktop-only system staging). Reuses the shared agenix master key and
# encrypted `restic-home-password.age` / `rclone-conf.age` in `servers/secrets/`.
{
  config,
  lib,
  pkgs,
  flakeTarget ? "ubuntu",
  ...
}:
let
  user = "mitac";
  backupUnit = "restic-backups-home.service";
  repository = "rclone:gdrive:restic/${flakeTarget}-home";

  retentionOpts = [
    "--keep-daily 7"
    "--keep-weekly 5"
    "--keep-monthly 12"
  ];

  backupExcludes = [
    "/home/${user}/.cache"
    "/home/${user}/.local/share/Trash"
    "/home/${user}/**/node_modules"
    "/home/${user}/**/.direnv"
    "/home/${user}/**/target"
    "/home/${user}/.npm"
    "/home/${user}/.local/share/pnpm/store"
    "/home/${user}/.bash_history"
    "/home/${user}/.local/state/bash/history"
    "/home/${user}/.bash_profile"
    "/home/${user}/.bashrc"
    "/home/${user}/.nix-defexpr"
    "/home/${user}/.nix-profile"
    "/home/${user}/.config/gh/hosts.yml"
    "/home/${user}/.config/gh/hosts.yml.backup"
    "/home/${user}/.config/rclone/rclone.conf"
  ];

  agenixResticPassword =
    config.age.secrets."restic-home-password".path or "/run/agenix/restic-home-password";
  agenixRcloneConf = config.age.secrets."rclone-conf".path or "/run/agenix/rclone-conf";

  # Copy read-only /run/agenix/rclone-conf to a writable RuntimeDirectory file
  # so rclone can refresh expired OAuth tokens without failing.
  runtimeRcloneConfigFile = "/run/restic-backups-home/rclone.conf";

  clearRuntimeRclone = pkgs.writeShellScript "restic-home-clear-runtime" ''
    set -eu
    rm -f "${runtimeRcloneConfigFile}"
  '';

  resticBackupCmd = pkgs.writeShellScriptBin "backup" ''
    set -euo pipefail

    unit="${backupUnit}"
    timer="restic-backups-home.timer"
    remote_name="gdrive"
    agenix_rclone_conf=${lib.escapeShellArg agenixRcloneConf}
    agenix_pw_file=${lib.escapeShellArg agenixResticPassword}

    PATH="${
      lib.makeBinPath [
        pkgs.rclone
        pkgs.restic
        pkgs.jq
        pkgs.openssh
        pkgs.systemd
        pkgs.coreutils
        pkgs.gawk
      ]
    }:/run/wrappers/bin:/run/current-system/sw/bin:$PATH"

    resolve_writable_rclone_conf() {
      if [ -n "''${RCLONE_CONFIG:-}" ]; then
        export RCLONE_CONFIG
        return 0
      fi
      if [ ! -r "$agenix_rclone_conf" ]; then
        printf 'error: %s is not readable (install /etc/agenix/master.key and rebuild)\n' \
          "$agenix_rclone_conf" >&2
        exit 1
      fi
      local runtime_dir="''${XDG_RUNTIME_DIR:-/tmp}"
      local runtime_conf="''${runtime_dir%/}/backup-rclone-$(id -u).conf"
      install -m 0600 "$agenix_rclone_conf" "$runtime_conf"
      export RCLONE_CONFIG="$runtime_conf"
    }

    prepare_restic_env() {
      if [ -z "''${RESTIC_PASSWORD:-}" ] && [ -z "''${RESTIC_PASSWORD_FILE:-}" ] && [ -z "''${RESTIC_PASSWORD_COMMAND:-}" ]; then
        if [ -r "$agenix_pw_file" ]; then
          export RESTIC_PASSWORD_FILE="$agenix_pw_file"
        else
          printf 'error: %s is not readable (install /etc/agenix/master.key and rebuild)\n' \
            "$agenix_pw_file" >&2
          exit 1
        fi
      fi
      export RESTIC_CACHE_DIR="/var/cache/restic-backups-home"
      export RESTIC_REPOSITORY="''${RESTIC_REPOSITORY:-${repository}}"
      resolve_writable_rclone_conf
    }

    cmd="''${1:-help}"
    case "$cmd" in
      -h|--help|help)
        cat <<'EOF'
    backup — headless restic/rclone helper (${repository})

    Commands:
      backup run                     Start systemd backup service
      backup log                     Follow backup unit journal
      backup status                  Show unit & timer status
      backup about                   Check Google Drive connectivity (rclone about)
      backup snapshots | ls | find | restore | forget | prune | unlock ...
    EOF
        ;;
      run|start)
        shift
        sudo systemctl start "$unit"
        printf 'started %s (follow logs: backup log)\n' "$unit"
        ;;
      log|logs)
        shift
        exec journalctl -u "$unit" -f "$@"
        ;;
      status)
        systemctl status "$unit" "$timer" --no-pager || true
        ;;
      about)
        shift
        resolve_writable_rclone_conf
        exec rclone about "''${remote_name}:" "$@"
        ;;
      *)
        prepare_restic_env
        exec ${lib.getExe pkgs.restic} "$@"
        ;;
    esac
  '';
in
{
  environment.systemPackages = with pkgs; [
    restic
    rclone
    resticBackupCmd
  ];

  services.restic.backups.home = {
    inherit user repository;
    rcloneConfigFile = runtimeRcloneConfigFile;
    createWrapper = false;
    paths = [ "/home/${user}" ];
    exclude = backupExcludes;
    passwordFile = agenixResticPassword;
    initialize = true;
    pruneOpts = retentionOpts;

    backupPrepareCommand = ''
      if [ ! -r ${lib.escapeShellArg agenixResticPassword} ]; then
        echo "restic-home: ${agenixResticPassword} is not readable" >&2
        exit 1
      fi
      if [ ! -r ${lib.escapeShellArg agenixRcloneConf} ]; then
        echo "restic-home: ${agenixRcloneConf} is not readable" >&2
        exit 1
      fi
      ${pkgs.coreutils}/bin/install -m 0600 ${lib.escapeShellArg agenixRcloneConf} ${lib.escapeShellArg runtimeRcloneConfigFile}
    '';

    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  systemd.services.restic-backups-home = {
    path = [
      pkgs.rclone
      pkgs.openssh
      pkgs.coreutils
    ];
    serviceConfig.ExecStopPost = [ "+${clearRuntimeRclone}" ];
  };
}
