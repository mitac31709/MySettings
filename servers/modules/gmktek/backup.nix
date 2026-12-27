# Headless server restic backup to Google Drive (`rclone:gdrive:restic/<host>-home`).
#
# restic は root で動かす。Docker コンテナが作った、mitac では読めないファイル
#（~/AdGuardHome/data、~/ntopng/data、redis の dump.rdb など）をバックアップに含めるため。
# Immich の Postgres データディレクトリは、動いているファイルをそのままコピーせず、
# バックアップの直前に pg_dumpall で SQL を書き出して、そのファイルを対象に含める。
{
  config,
  lib,
  pkgs,
  ...
}:
let
  homeUser = "mitac";
  unit = "restic-backups-home.service";
  # NOTE: the repository path follows networking.hostName. When the host was renamed from
  # ubuntu to gmktek (2026-12), the existing Google Drive folder restic/ubuntu-home was
  # moved to restic/gmktek-home (rclone moveto) before the first backup under the new name.
  # If you rename the host again, move the folder first or restic will start an empty repo.
  repository = "rclone:gdrive:restic/${config.networking.hostName}-home";
  passwordFile = config.age.secrets."restic-home-password".path;
  agenixRcloneConf = config.age.secrets."rclone-conf".path;
  # Copy read-only agenix rclone.conf into systemd's RuntimeDirectory so rclone can refresh OAuth tokens.
  runtimeRcloneConf = "/run/restic-backups-home/rclone.conf";

  immichEnvFile = "/home/${homeUser}/immich-app/.env";
  immichDumpDir = "/home/${homeUser}/backups/immich";
  immichDumpFile = "${immichDumpDir}/immich-db.sql.gz";
  immichContainer = "immich_postgres";

  # 失敗したらバックアップ全体を失敗させる（pre-start の set -e に加えて、ここでも pipefail）。
  dumpImmichDb = pkgs.writeShellScript "dump-immich-db" ''
    set -euo pipefail

    env_file=${lib.escapeShellArg immichEnvFile}
    dump_dir=${lib.escapeShellArg immichDumpDir}
    dump_file=${lib.escapeShellArg immichDumpFile}
    tmp_file="$dump_file.tmp.$$"
    docker=${lib.escapeShellArg "${pkgs.docker}/bin/docker"}
    gzip=${lib.escapeShellArg "${pkgs.gzip}/bin/gzip"}

    cleanup() { ${pkgs.coreutils}/bin/rm -f "$tmp_file"; }
    trap cleanup EXIT

    if [ ! -f "$env_file" ]; then
      echo "dump-immich-db: Immich の設定ファイルがありません: $env_file" >&2
      exit 1
    fi

    # パスワードなど他の値は使わず、ユーザー名の行だけ読む。
    db_user="$(${pkgs.gnugrep}/bin/grep -E '^DB_USERNAME=' "$env_file" \
      | ${pkgs.coreutils}/bin/tail -n 1 \
      | ${pkgs.coreutils}/bin/cut -d= -f2- \
      | ${pkgs.coreutils}/bin/tr -d '[:space:]"')"
    if [ -z "$db_user" ]; then
      echo "dump-immich-db: $env_file に DB_USERNAME がありません" >&2
      exit 1
    fi

    if ! "$docker" inspect -f '{{.State.Running}}' ${lib.escapeShellArg immichContainer} 2>/dev/null \
      | ${pkgs.gnugrep}/bin/grep -qx true; then
      echo "dump-immich-db: コンテナ ${immichContainer} が起動していません" >&2
      exit 1
    fi

    ${pkgs.coreutils}/bin/install -d -m 0700 "$dump_dir"
    ${pkgs.coreutils}/bin/chmod 0700 "$dump_dir"

    "$docker" exec ${lib.escapeShellArg immichContainer} \
      pg_dumpall --clean --if-exists -U "$db_user" \
      | "$gzip" -c > "$tmp_file"

    if [ ! -s "$tmp_file" ]; then
      echo "dump-immich-db: 書き出したファイルが空です" >&2
      exit 1
    fi

    ${pkgs.coreutils}/bin/chmod 0600 "$tmp_file"
    ${pkgs.coreutils}/bin/mv -f "$tmp_file" "$dump_file"
    ${pkgs.coreutils}/bin/chmod 0600 "$dump_file"
    echo "dump-immich-db: wrote $dump_file ($(${pkgs.coreutils}/bin/stat -c %s "$dump_file") bytes)"
  '';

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
        # サービスは root 所有の /var/cache/restic-backups-home を使う。
        # 手で動かすときは mitac が書ける場所を使う。
        export RESTIC_CACHE_DIR="''${RESTIC_CACHE_DIR:-''${XDG_CACHE_HOME:-$HOME/.cache}/restic-backups-home}"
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
    user = "root";
    inherit repository passwordFile;
    rcloneConfigFile = runtimeRcloneConf;
    createWrapper = false;
    paths = [ "/home/${homeUser}" ];
    exclude = [
      "/home/${homeUser}/.cache"
      "/home/${homeUser}/**/node_modules"
      "/home/${homeUser}/**/__pycache__"
      "/home/${homeUser}/**/.venv"
      "/home/${homeUser}/.npm"
      "/home/${homeUser}/.bash_history"
      "/home/${homeUser}/.config/gh/hosts.yml"
      "/home/${homeUser}/.config/rclone/rclone.conf"
      # 共有ワークスペースの一時領域・重い再生成可能な成果物はバックアップ対象外。
      "/home/${homeUser}/scratch"
      "/home/${homeUser}/artifacts"
      # AI ツール・開発ツールのキャッシュや再取得可能なバイナリ群。
      "/home/${homeUser}/.hermes/cache"
      "/home/${homeUser}/.hermes/tools"
      "/home/${homeUser}/.hermes/browser-profiles"
      "/home/${homeUser}/.hermes/installs"
      "/home/${homeUser}/.openclaw/cache"
      "/home/${homeUser}/.openclaw/logs"
      "/home/${homeUser}/.openclaw/tmp"
      "/home/${homeUser}/.openclaw/sandboxes"
      "/home/${homeUser}/.t3/runtime"
      "/home/${homeUser}/.t3/caches"
      "/home/${homeUser}/.cursor-server"
      "/home/${homeUser}/.gradle"
      "/home/${homeUser}/.android"
      "/home/${homeUser}/Android"
      "/home/${homeUser}/.local/share/pnpm"
      "/home/${homeUser}/.local/share/uv"
      # 稼働中の Postgres データファイルはコピーせず、backupPrepareCommand の dump を使う。
      "/home/${homeUser}/immich-app/postgres"
      # WebMirror のミラー画像本体 (~22GB) と httrack キャッシュバックアップは再取得可能なため除外。
      "/home/${homeUser}/webmirror/Web/subs"
      "/home/${homeUser}/webmirror/Web/_tools/hts-cache-backup-*"
    ];
    initialize = true;
    pruneOpts = [
      "--keep-daily 7"
      "--keep-weekly 5"
      "--keep-monthly 12"
    ];
    backupPrepareCommand = ''
      ${pkgs.coreutils}/bin/install -m 0600 ${lib.escapeShellArg agenixRcloneConf} ${lib.escapeShellArg runtimeRcloneConf}
      ${dumpImmichDb}
    '';
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  systemd.services.restic-backups-home = {
    path = [ pkgs.rclone ];
    after = [ "docker.service" ];
    wants = [ "docker.service" ];
  };
}
