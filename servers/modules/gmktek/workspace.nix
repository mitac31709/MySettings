# Shared human + AI workspace layout and manual/report-driven cleanup for `gmktek`.
#
# Policy (chosen by mitac):
#   - 3-tier layout under /home/mitac:
#       ~/scratch    Temporary work, scripts, downloads, screenshots (not backed up)
#       ~/artifacts  Heavy generated outputs: videos, builds, archives (not backed up)
#       ~/projects   Long-term Git repositories (existing ~/repos kept for compat)
#   - No automatic deletion: a weekly timer writes a disk/clutter report and
#     `cleanup` provides safe inspection, dry-run, and interactive pruning.
{
  lib,
  pkgs,
  ...
}:
let
  user = "mitac";
  group = "users";
  homeDir = "/home/${user}";
  reportFile = "${homeDir}/.cache/cleanup-report.txt";
  flagFile = "${homeDir}/.cache/cleanup-advisory";

  cleanupCmd = pkgs.writeShellApplication {
    name = "cleanup";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
      gawk
      gnugrep
      gnused
      util-linux
    ];
    text = ''
      set -euo pipefail

      HOME_DIR="''${HOME:-${homeDir}}"
      SCRATCH="$HOME_DIR/scratch"
      ARTIFACTS="$HOME_DIR/artifacts"
      PROJECTS="$HOME_DIR/projects"
      REPOS="$HOME_DIR/repos"
      OPENCLAW="$HOME_DIR/.openclaw"
      HERMES="$HOME_DIR/.hermes"
      T3="$HOME_DIR/.t3"
      FLAG_FILE="${flagFile}"

      DRY_RUN=0
      YES=0
      DAYS=""

      usage() {
        cat <<'EOF'
      Usage: cleanup [command] [options]

      Commands:
        status | report      ディスク使用量と整理候補のレポートを表示（既定・削除なし）
        dry-run              整理候補の一覧を表示（何も削除しない）
        scratch              ~/scratch の古いファイルを削除（既定: 7日超）
        artifacts            ~/artifacts の古いファイルを削除（既定: 30日超）
        tmp                  /tmp の mitac 所有の古いファイルを削除（既定: 3日超）
        caches               再生成可能なツールキャッシュを整理（OpenClaw/uv/pnpm/Docker）
        all                  scratch / tmp / caches を順に対話整理（artifacts は明示実行のみ）
        -h | --help          このヘルプを表示

      Options:
        --days N             対象にする経過日数を指定（0 で全件対象）
        --all                経過日数に関係なく全件対象（scratch / artifacts 用）
        -n | --dry-run       削除せず対象だけ表示
        -y | --yes           確認プロンプトを省略
      EOF
      }

      dir_size() {
        local p="$1"
        if [ -e "$p" ]; then
          du -sh "$p" 2>/dev/null | cut -f1
        else
          echo "-"
        fi
      }

      dir_kb() {
        local p="$1"
        if [ -e "$p" ]; then
          du -sk "$p" 2>/dev/null | cut -f1
        else
          echo 0
        fi
      }

      dir_count() {
        local p="$1"
        if [ -d "$p" ]; then
          find "$p" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l
        else
          echo 0
        fi
      }

      confirm() {
        local prompt="$1"
        if [ "$YES" -eq 1 ]; then
          return 0
        fi
        printf '%s [y/N]: ' "$prompt"
        local ans=""
        IFS= read -r ans || return 1
        case "$ans" in
          y|Y|yes|YES) return 0 ;;
          *) return 1 ;;
        esac
      }

      show_report() {
        local root_line root_pct
        root_line="$(df -h / | awk 'NR==2 {printf "%s / %s (%s used, %s avail)", $3, $2, $5, $4}')"
        root_pct="$(df --output=pcent / | awk 'NR==2 {gsub(/[^0-9]/,""); print $1}')"

        printf '=== gmktek Cleanup Report (%s) ===\n' "$(date '+%Y-%m-%d %H:%M %Z')"
        printf 'Root (/): %s\n\n' "$root_line"

        printf '[Workspace]\n'
        printf '  ~/%-22s %8s  (%s items)\n' 'scratch' "$(dir_size "$SCRATCH")" "$(dir_count "$SCRATCH")"
        printf '  ~/%-22s %8s  (%s items)\n' 'artifacts' "$(dir_size "$ARTIFACTS")" "$(dir_count "$ARTIFACTS")"
        printf '  ~/%-22s %8s  (%s items)\n' 'projects' "$(dir_size "$PROJECTS")" "$(dir_count "$PROJECTS")"
        printf '  ~/%-22s %8s  (%s items)\n' 'repos (legacy)' "$(dir_size "$REPOS")" "$(dir_count "$REPOS")"

        printf '\n[Temp & AI Caches]\n'
        local tmp_mitac_cnt tmp_mitac_old
        tmp_mitac_cnt="$(find /tmp -mindepth 1 -maxdepth 1 -user "$USER" 2>/dev/null | wc -l)"
        tmp_mitac_old="$(find /tmp -mindepth 1 -maxdepth 1 -user "$USER" -mtime +3 2>/dev/null | wc -l)"
        printf '  %-24s %8s  (mitac: %s items, >3d: %s)\n' '/tmp' "$(dir_size /tmp)" "$tmp_mitac_cnt" "$tmp_mitac_old"
        printf '  ~/%-22s %8s\n' '.openclaw/cache' "$(dir_size "$OPENCLAW/cache")"
        printf '  ~/%-22s %8s\n' '.openclaw/tmp' "$(dir_size "$OPENCLAW/tmp")"
        if [ -d "$HERMES" ]; then
          printf '  ~/%-22s %8s\n' '.hermes/cache (legacy)' "$(dir_size "$HERMES/cache")"
          printf '  ~/%-22s %8s\n' '.hermes/tools (legacy)' "$(dir_size "$HERMES/tools")"
        fi
        printf '  ~/%-22s %8s\n' '.t3' "$(dir_size "$T3")"
        printf '  ~/%-22s %8s\n' '.cursor-server' "$(dir_size "$HOME_DIR/.cursor-server")"
        printf '  ~/%-22s %8s\n' '.cache' "$(dir_size "$HOME_DIR/.cache")"

        if [ -d "$HERMES/tools" ]; then
          local dup_tools
          dup_tools="$(find "$HERMES/tools" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sed -E 's/-[0-9].*$//' | sort | uniq -d || true)"
          if [ -n "$dup_tools" ]; then
            printf '\n[Hermes duplicate tool versions]\n'
            while IFS= read -r prefix; do
              [ -z "$prefix" ] && continue
              printf '  %s:\n' "$prefix"
              du -sh "$HERMES/tools/$prefix"-* 2>/dev/null | sort -hr | sed 's/^/    /'
            done <<<"$dup_tools"
          fi
        fi

        if command -v docker >/dev/null 2>&1; then
          printf '\n[Docker]\n'
          docker system df 2>/dev/null | sed 's/^/  /' || echo "  (docker inaccessible)"
        fi

        local scratch_kb artifacts_kb openclaw_cache_kb hermes_cache_kb total_mb
        scratch_kb="$(dir_kb "$SCRATCH")"
        artifacts_kb="$(dir_kb "$ARTIFACTS")"
        openclaw_cache_kb="$(dir_kb "$OPENCLAW/cache")"
        hermes_cache_kb="$(dir_kb "$HERMES/cache")"
        total_mb=$(( (scratch_kb + artifacts_kb + openclaw_cache_kb + hermes_cache_kb) / 1024 ))

        printf '\nSummary: scratch+artifacts+ai-cache = %d MB, root = %s%%\n' "$total_mb" "$root_pct"
        printf 'Hint: cleanup dry-run で対象確認、cleanup scratch / cleanup tmp / cleanup caches で整理できます。\n'

        # Update advisory flag when invoked by the report timer or user.
        if [ -w "$(dirname "$FLAG_FILE")" ] || mkdir -p "$(dirname "$FLAG_FILE")" 2>/dev/null; then
          if [ "$root_pct" -ge 70 ] || [ "$total_mb" -ge 5120 ] || [ "$tmp_mitac_old" -ge 50 ]; then
            printf 'cleanup 推奨: root %s%% / 一時・キャッシュ計 %d MB / /tmp(>3d) %s件 (cleanup で確認)\n' \
              "$root_pct" "$total_mb" "$tmp_mitac_old" > "$FLAG_FILE"
          else
            rm -f "$FLAG_FILE"
          fi
        fi
      }

      prune_dir_by_age() {
        local label="$1"
        local dir="$2"
        local days="$3"
        local only_user="''${4:-0}"

        if [ ! -d "$dir" ]; then
          echo "[$label] directory not found: $dir"
          return 0
        fi

        local -a find_args=("$dir" -mindepth 1 -maxdepth 1)
        if [ "$only_user" -eq 1 ]; then
          find_args+=(-user "$USER")
        fi
        if [ "$days" -gt 0 ]; then
          find_args+=(-mtime +"$days")
        fi

        mapfile -d "" -t targets < <(find "''${find_args[@]}" -print0 2>/dev/null || true)

        if [ "''${#targets[@]}" -eq 0 ]; then
          echo "[$label] 対象なし (dir=$dir, >''${days}d)"
          return 0
        fi

        echo "[$label] 対象 ''${#targets[@]} 件 (dir=$dir, >''${days}d):"
        du -sh -- "''${targets[@]}" 2>/dev/null | sort -hr | head -n 30 | sed 's/^/  /'
        if [ "''${#targets[@]}" -gt 30 ]; then
          echo "  ... (+$(( ''${#targets[@]} - 30 )) more)"
        fi

        if [ "$DRY_RUN" -eq 1 ]; then
          echo "[$label] dry-run: 削除しませんでした。"
          return 0
        fi

        if confirm "[$label] これら ''${#targets[@]} 件を削除しますか？"; then
          rm -rf -- "''${targets[@]}"
          echo "[$label] 削除しました。"
        else
          echo "[$label] スキップしました。"
        fi
      }

      prune_caches() {
        echo "[caches] 再生成可能なキャッシュを整理します。"
        local -a openclaw_sub=(
          "$OPENCLAW/cache/shell-snapshots"
          "$OPENCLAW/logs"
        )
        for sub in "''${openclaw_sub[@]}"; do
          if [ -d "$sub" ]; then
            prune_dir_by_age "openclaw:$(basename "$sub")" "$sub" "''${DAYS:-7}" 0
          fi
        done
        local -a hermes_sub=(
          "$HERMES/cache/scratch"
          "$HERMES/cache/terminal-output"
          "$HERMES/cache/spillover"
          "$HERMES/cache/web"
        )
        for sub in "''${hermes_sub[@]}"; do
          if [ -d "$sub" ]; then
            prune_dir_by_age "hermes:$(basename "$sub")" "$sub" "''${DAYS:-7}" 0
          fi
        done

        if command -v uv >/dev/null 2>&1; then
          if [ "$DRY_RUN" -eq 1 ]; then
            echo "[uv] dry-run: uv cache prune (現在 $(dir_size "$HOME_DIR/.cache/uv"))"
          elif confirm "[uv] uv cache prune を実行しますか？ (現在 $(dir_size "$HOME_DIR/.cache/uv"))"; then
            uv cache prune || true
          fi
        fi

        if command -v pnpm >/dev/null 2>&1; then
          if [ "$DRY_RUN" -eq 1 ]; then
            echo "[pnpm] dry-run: pnpm store prune (現在 $(dir_size "$HOME_DIR/.local/share/pnpm"))"
          elif confirm "[pnpm] pnpm store prune を実行しますか？ (現在 $(dir_size "$HOME_DIR/.local/share/pnpm"))"; then
            pnpm store prune || true
          fi
        fi

        if command -v docker >/dev/null 2>&1; then
          if [ "$DRY_RUN" -eq 1 ]; then
            echo "[docker] dry-run: docker system prune"
            docker system df 2>/dev/null | sed 's/^/  /' || true
          elif confirm "[docker] 未使用のイメージ/ビルドキャッシュを prune しますか？ (docker system prune -f)"; then
            docker system prune -f || true
          fi
        fi
      }

      CMD="status"
      if [ "$#" -gt 0 ]; then
        case "$1" in
          -h|--help|help)
            usage
            exit 0
            ;;
          status|report|dry-run|scratch|artifacts|tmp|caches|all)
            CMD="$1"
            shift
            ;;
        esac
      fi

      while [ "$#" -gt 0 ]; do
        case "$1" in
          -n|--dry-run)
            DRY_RUN=1
            shift
            ;;
          -y|--yes)
            YES=1
            shift
            ;;
          --all)
            DAYS=0
            shift
            ;;
          --days)
            DAYS="''${2:?--days requires a number}"
            shift 2
            ;;
          -h|--help)
            usage
            exit 0
            ;;
          *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
        esac
      done

      case "$CMD" in
        status|report)
          show_report
          ;;
        dry-run)
          DRY_RUN=1
          prune_dir_by_age "scratch" "$SCRATCH" "''${DAYS:-7}" 0
          prune_dir_by_age "artifacts" "$ARTIFACTS" "''${DAYS:-30}" 0
          prune_dir_by_age "tmp" "/tmp" "''${DAYS:-3}" 1
          prune_caches
          ;;
        scratch)
          prune_dir_by_age "scratch" "$SCRATCH" "''${DAYS:-7}" 0
          ;;
        artifacts)
          prune_dir_by_age "artifacts" "$ARTIFACTS" "''${DAYS:-30}" 0
          ;;
        tmp)
          prune_dir_by_age "tmp" "/tmp" "''${DAYS:-3}" 1
          ;;
        caches)
          prune_caches
          ;;
        all)
          prune_dir_by_age "scratch" "$SCRATCH" "''${DAYS:-7}" 0
          prune_dir_by_age "tmp" "/tmp" "''${DAYS:-3}" 1
          prune_caches
          echo "Note: ~/artifacts は安全のため自動対象外です。整理時は cleanup artifacts を実行してください。"
          ;;
      esac
    '';
  };
in
{
  environment.systemPackages = [ cleanupCmd ];

  # Ensure the 3-tier workspace exists with no automatic age-based deletion (`-`).
  systemd.tmpfiles.rules = [
    "d ${homeDir}/scratch 0755 ${user} ${group} -"
    "d ${homeDir}/artifacts 0755 ${user} ${group} -"
    "d ${homeDir}/projects 0755 ${user} ${group} -"
  ];

  # Weekly report-only timer (never deletes files). Writes ~/.cache/cleanup-report.txt
  # and sets ~/.cache/cleanup-advisory when thresholds are exceeded.
  systemd.services.workspace-cleanup-report = {
    description = "Weekly disk and workspace cleanup report (no deletion)";
    path = [
      cleanupCmd
      pkgs.docker
      pkgs.uv
      pkgs.coreutils
    ];
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = group;
      Environment = [
        "HOME=${homeDir}"
        "USER=${user}"
      ];
      ExecStart = pkgs.writeShellScript "workspace-cleanup-report-run" ''
        set -euo pipefail
        mkdir -p "${homeDir}/.cache"
        ${lib.getExe cleanupCmd} report | tee "${reportFile}"
      '';
    };
  };

  systemd.timers.workspace-cleanup-report = {
    description = "Run weekly workspace cleanup report";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Sun *-*-* 10:00:00";
      Persistent = true;
    };
  };

  # Show a one-line advisory on interactive SSH login when cleanup is recommended.
  programs.bash.interactiveShellInit = ''
    if [ -s "${flagFile}" ]; then
      printf '\033[1;33m[notice]\033[0m %s\n' "$(cat "${flagFile}")"
    fi
  '';
}
