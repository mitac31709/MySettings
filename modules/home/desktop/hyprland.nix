# Hyprland Home Manager: standard Hyprland 0.57+ Lua desktop (UWSM) + Colorshell.
# Visual system: Colorshell (GTK4 + Astal) with pywal16 dynamic color engine from wallpaper
# (border color sync enabled), seeded with Nocturne Slate wallpaper (lib/theme.nix).
# Ecosystem: colorshell, hyprpaper, hyprsunset, hyprlock, hypridle, hyprshot, hyprpicker, satty, rofi.
{
  inputs,
  config,
  pkgs,
  lib,
  flakeTarget ? "chromebook",
  ...
}:

let
  theme = import ../../../lib/theme.nix;
  p = theme.palette;
  wallpaperPng = theme.mkWallpaper pkgs;
  cursorSizeStr = toString theme.cursor.size;

  wallpaperExtensions = [
    "png"
    "jpg"
    "jpeg"
    "webp"
    "avif"
    "bmp"
    "gif"
  ];
  isWallpaperFile =
    name: lib.any (ext: lib.hasSuffix ".${ext}" (lib.toLower name)) wallpaperExtensions;
  repoWallpapersDir = ./wallpapers;
  repoWallpaperFiles =
    if builtins.pathExists repoWallpapersDir then
      lib.mapAttrs'
        (name: _: lib.nameValuePair "wallpapers/${name}" { source = repoWallpapersDir + "/${name}"; })
        (
          lib.filterAttrs (name: type: (type == "regular" || type == "symlink") && isWallpaperFile name) (
            builtins.readDir repoWallpapersDir
          )
        )
    else
      { };

  isChromebook = flakeTarget == "chromebook";
  inputSection = if isChromebook then "入力・Chromebook" else "入力・VAIO";
  powerSection = if isChromebook then "電源・Type-C" else "電源・省電力";
  repoPath = config.mitac.repoPath;
  flakeUpdateCheck = lib.getExe config.mitac.scripts.flakeUpdateCheck;
  flakeUpdate = lib.getExe config.mitac.scripts.flakeUpdate;
  mySettingsStatus = lib.getExe config.mitac.scripts.mySettingsStatus;

  colorshellPkg = pkgs.callPackage ../../../pkgs/colorshell {
    baseColorshell = inputs.colorshell.packages.${pkgs.stdenv.hostPlatform.system}.colorshell;
  };
  # pkgs/agent-run-status speaks the t3code 0.1.11 orchestration v2 RPC. A version
  # bump that moves t3code fails evaluation here instead of shipping a silent mismatch.
  agentRunStatus =
    if pkgs.t3code.version != "0.1.11" then
      throw "agent-run-status expects t3code 0.1.11, but pkgs.t3code is ${pkgs.t3code.version}. Update pkgs/agent-run-status before bumping t3code."
    else
      pkgs.callPackage ../../../pkgs/agent-run-status { };
  agentRunBin = lib.getExe agentRunStatus;
  t3Bin = "${pkgs.t3code}/bin/t3";
  t3DesktopBin = "${pkgs.t3code}/bin/t3code-desktop";
  xdgOpenBin = lib.getExe' pkgs.xdg-utils "xdg-open";
  colorshellBin = lib.getExe config.programs.colorshell.package;
  ghosttyBin = "${pkgs.ghostty}/bin/ghostty";
  flakeUpdateRunner = pkgs.writeShellScript "run-flake-update" ''
    rc=0
    ${flakeUpdate} || rc=$?
    printf '\n終了コード: %d [Enter で閉じる] ' "$rc"
    IFS= read -r _ || true
  '';
  openFlakeUpdate = pkgs.writeShellScriptBin "open-flake-update" ''
    exec ${ghosttyBin} -e ${flakeUpdateRunner}
  '';
  # rebuild is a bash function (modules/home/core/shell.nix), so run it in an
  # interactive shell from the pill's left click.
  openRebuild = pkgs.writeShellScriptBin "open-rebuild" ''
    exec ${ghosttyBin} -e ${pkgs.bash}/bin/bash -ic "rebuild; printf '\n[Enter で閉じる] '; read -r _"
  '';
  rofiBin = lib.getExe config.programs.rofi.package;
  yaziBin = "${pkgs.yazi}/bin/yazi";
  nemoBin = "${pkgs.nemo-with-extensions}/bin/nemo";
  hyprlockBin = "${pkgs.hyprlock}/bin/hyprlock";
  hyprpickerBin = "${pkgs.hyprpicker}/bin/hyprpicker";
  hyprctlBin = "${pkgs.hyprland}/bin/hyprctl";
  pactl = "${pkgs.pulseaudio}/bin/pactl";
  brightnessctl = "${pkgs.brightnessctl}/bin/brightnessctl";
  btopBin = "${pkgs.btop}/bin/btop";
  nmtuiBin = "${pkgs.networkmanager}/bin/nmtui";
  openBtop = pkgs.writeShellScript "colorshell-open-btop" ''
    exec ${ghosttyBin} -e ${btopBin}
  '';
  openNmtui = pkgs.writeShellScript "colorshell-open-nmtui" ''
    exec ${ghosttyBin} -e ${nmtuiBin}
  '';

  # Initial writable hyprpaper.conf seeded for Colorshell (hyprpaper 0.8+ block syntax).
  initialHyprpaperConf = pkgs.writeText "hyprpaper-initial.conf" ''
    # Initial hyprpaper config seeded for Colorshell (writable so wallpaper changes persist).
    splash = false
    ipc = true

    wallpaper {
        monitor =
        path = ${config.home.homeDirectory}/wallpapers/nocturne-slate.png
        fit_mode = cover
    }
  '';

  # Safe wrapper for Hyprland 0.57+ Lua `hl.dsp.exec_cmd(...)` via hyprctl dispatch.
  # Accepts either a single shell command string or argv tokens.
  hyprExec = pkgs.writeShellApplication {
    name = "hypr-exec";
    runtimeInputs = [
      pkgs.hyprland
      pkgs.jq
    ];
    text = ''
      if [ "$#" -eq 0 ]; then
        exit 0
      fi
      if [ "$#" -eq 1 ]; then
        cmd="$1"
      else
        cmd=""
        for arg in "$@"; do
          cmd+="''${cmd:+ }$(printf '%q' "$arg")"
        done
      fi
      lua_expr="$(jq -rn --arg c "$cmd" '"hl.dsp.exec_cmd(" + ($c | tojson) + ")"')"
      exec ${hyprctlBin} dispatch "$lua_expr" >/dev/null
    '';
  };
  hyprExecBin = lib.getExe hyprExec;

  # pactl +N% has no ceiling; cap volume at 100% to avoid soft-boost distortion.
  volumeUp = pkgs.writeShellScript "volume-up" ''
    out="$(${pactl} get-sink-volume @DEFAULT_SINK@)" || exit 1
    if [[ "$out" =~ ([0-9]+)% ]]; then
      vol="''${BASH_REMATCH[1]}"
    else
      exit 1
    fi
    new=$((vol + 5))
    if [ "$new" -gt 100 ]; then
      new=100
    fi
    exec ${pactl} set-sink-volume @DEFAULT_SINK@ "''${new}%"
  '';

  snipOverlayPkg = pkgs.callPackage ../../../pkgs/snip-overlay { };
  snipThemeJson = pkgs.writeText "snip-overlay-theme.json" (
    builtins.toJSON {
      inherit (p)
        bg
        surface
        surfaceAlt
        surfaceHover
        border
        borderStrong
        fg
        fgSecondary
        fgMuted
        accent
        accentAlt
        accentSoft
        danger
        dangerSoft
        ;
      radiusPopup = theme.radius.popup;
      radiusControl = theme.radius.control;
    }
  );

  screenshotBin = pkgs.writeShellApplication {
    name = "screenshot";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.hyprshot
      pkgs.jq
      pkgs.libnotify
      config.programs.rofi.package
      pkgs.satty
      snipOverlayPkg
      pkgs.wl-clipboard
    ];
    text = ''
      mode="''${1:-region}"
      out_dir="$HOME/Pictures/Screenshots"
      mkdir -p "$out_dir"
      out_pattern="$out_dir/screenshot-%Y%m%d-%H%M%S.png"

      if [ "$mode" = "menu" ]; then
        choice="$(
          printf '%s\n' \
            "オーバーレイ（範囲・自由・ウィンドウ・全画面切替） (Super+Shift+S / Print)" \
            "ウィンドウ選択モードで開始 (Super+Print)" \
            "自由選択モードで開始" \
            "範囲選択 → 即クリップボード" \
            "全画面（出力） → 即クリップボード (Ctrl+Print)" \
            | rofi -dmenu -i -p 'スクリーンショット' || true
        )"
        case "$choice" in
          "オーバーレイ"*) mode="region" ;;
          "ウィンドウ選択"*) mode="window" ;;
          "自由選択"*) mode="freeform" ;;
          "範囲選択 → 即"*) mode="quick-region" ;;
          "全画面（出力） → 即"*) mode="quick-full" ;;
          *) exit 0 ;;
        esac
      fi

      open_satty() {
        local file="$1"
        local tool="$2"
        wl-copy --type image/png < "$file"
        satty \
          --filename "$file" \
          --initial-tool "$tool" \
          --output-filename "$out_pattern" \
          --copy-command wl-copy \
          --early-exit copy \
          --early-exit save \
          --actions-on-enter save-to-clipboard \
          --actions-on-enter exit \
          --actions-on-escape exit \
          --corner-roundness ${toString theme.radius.window}
      }

      tmp="$(mktemp --suffix=.png)"
      trap 'rm -f "$tmp"' EXIT

      run_overlay() {
        local init_mode="$1"
        local init_action="$2"
        local meta=""
        meta="$(snip-overlay --mode "$init_mode" "--$init_action" --output "$tmp" --theme-json "${snipThemeJson}")" || exit 0
        [ -s "$tmp" ] || exit 0
        local final_action
        final_action="$(printf '%s\n' "$meta" | jq -r '.action // "edit"')"
        if [ "$final_action" = "quick" ]; then
          wl-copy --type image/png < "$tmp"
          notify-send "スクリーンショット" "クリップボードへコピーしました" >/dev/null 2>&1 || true
        else
          open_satty "$tmp" arrow
        fi
      }

      case "$mode" in
        overlay|region)
          run_overlay region edit
          ;;
        freeform)
          run_overlay freeform edit
          ;;
        window)
          run_overlay window edit
          ;;
        full)
          run_overlay full edit
          ;;
        quick-region)
          run_overlay region quick
          ;;
        quick-full)
          hyprshot -m output -s -z -r >"$tmp" || exit 0
          [ -s "$tmp" ] || exit 0
          wl-copy --type image/png < "$tmp"
          notify-send "スクリーンショット" "全画面をクリップボードへコピーしました" >/dev/null 2>&1 || true
          ;;
        *)
          printf 'Usage: screenshot [overlay|region|freeform|window|full|quick-region|quick-full|menu]\n' >&2
          exit 2
          ;;
      esac
    '';
  };
  capsomniaPkg = pkgs.callPackage ../../../pkgs/capsomnia { };

  # Presentation marker toggled with `toggle-keep-screen-on` or Capsomnia Keep Display Awake.
  # XDG_RUNTIME_DIR is session-scoped so it clears automatically on logout.
  lockOnceCmd = pkgs.writeShellScript "hypr-lock-once" ''
    if ${pkgs.procps}/bin/pgrep -x hyprlock >/dev/null 2>&1; then
      exit 0
    fi
    exec ${hyprlockBin} "$@"
  '';
  idleDimCmd = pkgs.writeShellScript "hypr-idle-dim" ''
    if [ -e "''${XDG_RUNTIME_DIR}/hypr-keep-screen-on" ] || [ -e "''${XDG_RUNTIME_DIR}/capsomnia/keep-display-awake" ]; then
      exit 0
    fi
    ${brightnessctl} -s set 20% >/dev/null 2>&1 || true
  '';
  idleUndimCmd = pkgs.writeShellScript "hypr-idle-undim" ''
    ${brightnessctl} -r >/dev/null 2>&1 || true
  '';
  idleLockCmd = pkgs.writeShellScript "hypr-idle-lock" ''
    if [ -e "''${XDG_RUNTIME_DIR}/hypr-keep-screen-on" ] || [ -e "''${XDG_RUNTIME_DIR}/capsomnia/keep-display-awake" ]; then
      exit 0
    fi
    exec ${lockOnceCmd} --grace 5
  '';
  idleLockDpmsOffCmd = pkgs.writeShellScript "hypr-idle-lock-dpms-off" ''
    if [ -e "''${XDG_RUNTIME_DIR}/hypr-keep-screen-on" ] || [ -e "''${XDG_RUNTIME_DIR}/capsomnia/keep-display-awake" ]; then
      exit 0
    fi
    if ${pkgs.procps}/bin/pgrep -x hyprlock >/dev/null 2>&1; then
      exec ${hyprctlBin} dispatch 'hl.dsp.dpms({ action = "off" })'
    fi
  '';
  idleDpmsOffCmd = pkgs.writeShellScript "hypr-idle-dpms-off" ''
    if [ -e "''${XDG_RUNTIME_DIR}/hypr-keep-screen-on" ] || [ -e "''${XDG_RUNTIME_DIR}/capsomnia/keep-display-awake" ]; then
      exit 0
    fi
    exec ${hyprctlBin} dispatch 'hl.dsp.dpms({ action = "off" })'
  '';
  idleDpmsOnCmd = pkgs.writeShellScript "hypr-idle-dpms-on" ''
    ${hyprctlBin} dispatch 'hl.dsp.dpms({ action = "on" })' >/dev/null 2>&1 || true
    ${brightnessctl} -r >/dev/null 2>&1 || true
  '';
  lockBatteryCmd = pkgs.writeShellScript "hyprlock-battery" ''
    bat=""
    for b in /sys/class/power_supply/BAT*; do
      if [ -r "$b/capacity" ]; then
        bat="$b"
        break
      fi
    done
    [ -n "$bat" ] || exit 0
    cap="$(cat "$bat/capacity" 2>/dev/null || true)"
    stat="$(cat "$bat/status" 2>/dev/null || true)"
    [ -n "$cap" ] || exit 0
    case "$stat" in
      Charging) icon="󰂄" ;;
      Full|"Not charging") icon="󰁹" ;;
      *)
        if [ "$cap" -ge 80 ]; then icon="󰂁"
        elif [ "$cap" -ge 50 ]; then icon="󰁾"
        elif [ "$cap" -ge 20 ]; then icon="󰁻"
        else icon="󰂃"
        fi
        ;;
    esac
    printf '%s %s%%' "$icon" "$cap"
  '';
  lockMediaCmd = pkgs.writeShellScript "hyprlock-media" ''
    line="$(${pkgs.coreutils}/bin/timeout -k 0.2s 0.5s ${pkgs.playerctl}/bin/playerctl metadata --format '{{status}}	{{artist}} - {{title}}' 2>/dev/null || true)"
    [ -n "$line" ] || exit 0
    IFS=$'\t' read -r status meta <<< "$line"
    case "$status" in
      Playing) icon="󰎈" ;;
      Paused) icon="󰏤" ;;
      *) exit 0 ;;
    esac
    meta="''${meta# - }"
    meta="''${meta% - }"
    [ -n "$meta" ] || exit 0
    if [ "''${#meta}" -gt 52 ]; then
      meta="''${meta:0:51}…"
    fi
    printf '%s %s' "$icon" "$meta"
  '';
  lockStatusCmd = pkgs.writeShellScript "hyprlock-status" ''
    ssid=""
    for w in /sys/class/net/*/wireless; do
      [ -d "$w" ] || continue
      iface="''${w%/wireless}"
      iface="''${iface##*/}"
      out="$(${pkgs.coreutils}/bin/timeout -k 0.2s 0.5s ${pkgs.iw}/bin/iw dev "$iface" link 2>/dev/null || true)"
      while IFS= read -r line; do
        case "$line" in
          *"SSID: "*) ssid="''${line#*SSID: }"; break ;;
        esac
      done <<< "$out"
      [ -n "$ssid" ] && break
    done
    if [ -n "$ssid" ]; then
      printf '%s · %s  󰖩 %s' "${config.home.username}" "${flakeTarget}" "$ssid"
    else
      printf '%s · %s' "${config.home.username}" "${flakeTarget}"
    fi
  '';
  toggleKeepScreenOn = pkgs.writeShellApplication {
    name = "toggle-keep-screen-on";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.libnotify
    ];
    text = ''
      marker="''${XDG_RUNTIME_DIR}/hypr-keep-screen-on"
      if out="$(${capsomniaPkg}/bin/cpsm --json toggle --no-sleep 2>/dev/null)" \
        && printf '%s\n' "$out" | jq -e '.ok == true' >/dev/null 2>&1; then
        rm -f "$marker"
        awake="$(printf '%s\n' "$out" | jq -r '.result.awake_on // false')"
        timer_active="$(printf '%s\n' "$out" | jq -r '.result.timer.active // false')"
        rem_sec="$(printf '%s\n' "$out" | jq -r '.result.timer.remaining_seconds // empty')"
        if [ "$awake" = "true" ]; then
          if [ "$timer_active" = "true" ] && [ -n "$rem_sec" ]; then
            mins=$(( (rem_sec + 59) / 60 ))
            notify-send "画面常時オン: ON" "自動減光・ロック・消灯・蓋閉じスリープを抑止中（自動オフ: 約 ''${mins}分）" >/dev/null 2>&1 || true
          else
            notify-send "画面常時オン: ON" "自動減光・ロック・消灯・蓋閉じスリープを抑止しています" >/dev/null 2>&1 || true
          fi
        else
          notify-send "画面常時オン: OFF" "通常の自動減光・ロック・消灯・蓋閉じスリープに戻しました" >/dev/null 2>&1 || true
        fi
        exit 0
      fi

      if [ -e "$marker" ]; then
        rm -f "$marker"
        notify-send "画面常時オン: OFF" "通常の自動減光・ロック・消灯に戻しました" >/dev/null 2>&1 || true
      else
        touch "$marker"
        notify-send "画面常時オン: ON" "自動減光・ロック・消灯を抑止しています" >/dev/null 2>&1 || true
      fi
    '';
  };

  # Super+P: one-off command runner (`rofi -show run`).
  # Enter runs via hypr-exec; Shift+Enter (or Ctrl+Shift+Enter for custom
  # text) runs in an interactive Ghostty shell that waits before closing.
  rofiRunTerm = pkgs.writeShellScript "rofi-run-term" ''
    args=()
    for arg in "$@"; do
      if [[ "$arg" =~ [[:space:]] ]]; then
        printf -v q '%q' "$arg"
        args+=("$q")
      else
        args+=("$arg")
      fi
    done
    cmd="''${args[*]}"
    [ -n "$cmd" ] || exit 0
    exec ${ghosttyBin} -e ${pkgs.bash}/bin/bash -ic '
      eval "$1"
      rc=$?
      printf "\n終了コード: %d [Enter で閉じる] " "$rc"
      IFS= read -r _ || true
    ' _ "$cmd"
  '';
  rofiRunner = pkgs.writeShellScript "rofi-run" ''
    exec ${rofiBin} -show run \
      -mesg 'Enter: 実行  │  Shift+Enter: 端末で実行  │  Ctrl+(Shift+)Enter: 自由入力実行' \
      -run-command '${hyprExecBin} {cmd}' \
      -run-shell-command '${rofiRunTerm} {cmd}'
  '';
  # Super+N: switch to the lowest unused numbered workspace (no-op if current
  # workspace is already empty, ignoring pinned floating windows).
  # Super+Shift+N (`--move`): move the active window to that workspace and follow it.
  newWorkspace = pkgs.writeShellApplication {
    name = "hypr-new-workspace";
    runtimeInputs = [
      pkgs.jq
    ];
    text = ''
      mode="focus"
      if [ "''${1:-}" = "--move" ]; then
        mode="move"
      fi

      if [ "$mode" = "move" ]; then
        active_addr="$(${hyprctlBin} -j activewindow | jq -r '.address // empty')"
        [ -n "$active_addr" ] || exit 0
      else
        cur_id="$(${hyprctlBin} -j activeworkspace | jq -r '.id // empty')"
        if [ -n "$cur_id" ] && [ "$cur_id" -gt 0 ]; then
          non_pinned="$(
            ${hyprctlBin} -j clients | jq --argjson id "$cur_id" '
              [ .[] | select(.workspace.id == $id and (.pinned | not)) ] | length
            '
          )"
          if [ "$non_pinned" = "0" ]; then
            exit 0
          fi
        fi
      fi

      next_num="$(
        ${hyprctlBin} -j workspaces | jq -r '
          ([ .[] | .id | select(. != null and . > 0) ]) as $used |
          first(range(1; 1000) | select(. as $n | ($used | index($n) | not)))
        '
      )"
      [ -n "$next_num" ] || exit 0
      if [ "$mode" = "move" ]; then
        exec ${hyprctlBin} dispatch "hl.dsp.window.move({ workspace = $next_num })"
      else
        exec ${hyprctlBin} dispatch "hl.dsp.focus({ workspace = $next_num })"
      fi
    '';
  };
  openYazi = "${ghosttyBin} -e ${yaziBin}";

  ntpSync = pkgs.writeShellApplication {
    name = "ntp-sync";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.libnotify
      pkgs.systemd
    ];
    text = ''
      notify() {
        notify-send "$@" >/dev/null 2>&1 || true
      }

      if ! err="$(systemctl restart systemd-timesyncd.service 2>&1)"; then
        notify -u critical "NTP 時刻同期に失敗しました" "systemd-timesyncd の再起動が拒否または失敗しました: ''${err:-exit $?}"
        exit 1
      fi

      synced=0
      server=""
      status=""
      for _ in $(seq 1 20); do
        status="$(systemctl show -p StatusText --value systemd-timesyncd.service 2>/dev/null || true)"
        server="$(timedatectl show-timesync -p ServerName --value 2>/dev/null || true)"
        msg="$(timedatectl show-timesync -p NTPMessage --value 2>/dev/null || true)"
        if [ -n "$server" ] && [[ "$msg" != *"PacketCount=0"* ]]; then
          synced=1
          break
        fi
        sleep 0.25
      done

      now_jst="$(TZ="Asia/Tokyo" date '+%Y-%m-%d %H:%M:%S %Z')"
      now_utc="$(TZ="UTC" date '+%Y-%m-%d %H:%M:%S %Z')"
      if [ "$synced" -eq 1 ]; then
        body="$(printf '%s\n%s\n%s' "$now_jst" "$now_utc" "''${status:-server: $server}")"
        notify "NTP 時刻同期完了" "$body"
      else
        body="$(printf '%s\n%s\n%s' "$now_jst" "$now_utc" "''${status:-応答待ち（オフラインまたは同期待ち）}")"
        notify -u normal "NTP 時刻同期を要求しました" "$body"
      fi
    '';
  };

  jquakeOpen = pkgs.writeShellApplication {
    name = "jquake-open";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.hyprland
      pkgs.jq
      pkgs.libnotify
      pkgs.stalonetray
      pkgs.systemd
    ];
    text = ''
      # Raise the map without taking keyboard focus: forcing focus onto the
      # Java/AWT XWayland window can leave Ctrl/Alt logically held when a
      # modifier is released during the grab.
      raise_map() {
        ${hyprctlBin} dispatch 'hl.dsp.window.alter_zorder({ mode = "top", window = "class:^net-jquake-app-Main$" })' >/dev/null 2>&1 || true
      }

      mapfile -t ust < <(
        systemctl --user is-active \
          stalonetray-jquake.service \
          jquake.service \
          jquake-hypr-alert.service 2>/dev/null || true
      )
      if [ "''${ust[0]:-}" != "active" ] || [ "''${ust[1]:-}" != "active" ] || [ "''${ust[2]:-}" != "active" ]; then
        systemctl --user reset-failed stalonetray-jquake.service jquake.service jquake-hypr-alert.service >/dev/null 2>&1 || true
        systemctl --user start stalonetray-jquake.service jquake.service jquake-hypr-alert.service
      fi

      if ${hyprctlBin} clients -j 2>/dev/null | jq -e '[.[] | select(.class == "net-jquake-app-Main")] | length > 0' >/dev/null; then
        raise_map
        exit 0
      fi

      disp="''${DISPLAY:-:0}"
      clicked=0
      for _ in $(seq 1 40); do
        # Target AWT's child canvas directly so stalonetray hits XTrayIconPeer.
        if stalonetray -display "$disp" \
          --remote-click-icon sun-awt-X11-XCanvasPeer \
          --remote-click-button 1 \
          --remote-click-type double >/dev/null 2>&1; then
          clicked=1
          break
        fi
        sleep 0.25
      done

      if [ "$clicked" -eq 0 ]; then
        notify-send -u normal "JQuake" "トレイアイコンが見つかりません。状態を確認してください。" >/dev/null 2>&1 || true
        exit 1
      fi

      for _ in $(seq 1 20); do
        if ${hyprctlBin} clients -j 2>/dev/null | jq -e '[.[] | select(.class == "net-jquake-app-Main")] | length > 0' >/dev/null; then
          raise_map
          break
        fi
        sleep 0.1
      done
    '';
  };

  # Bar-button action: toggle the JQuake window. The service stays resident in
  # the tray (persistentMode + winChoice=2), so a WM_DELETE hides the window
  # back to the icon instead of quitting it.
  jquakeToggle = pkgs.writeShellApplication {
    name = "jquake-toggle";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.hyprland
      pkgs.jq
    ];
    text = ''
      if ${hyprctlBin} clients -j 2>/dev/null | jq -e '[.[] | select(.class == "net-jquake-app-Main")] | length > 0' >/dev/null; then
        ${hyprctlBin} dispatch 'hl.dsp.window.close({ window = "class:^net-jquake-app-Main$" })' >/dev/null 2>&1 || true
        for _ in $(seq 1 20); do
          if ! ${hyprctlBin} clients -j 2>/dev/null | jq -e '[.[] | select(.class == "net-jquake-app-Main")] | length > 0' >/dev/null; then
            break
          fi
          sleep 0.05
        done
        exit 0
      fi

      exec ${lib.getExe jquakeOpen}
    '';
  };

  jquakeMenu = pkgs.writeShellApplication {
    name = "jquake-menu";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.ghostty
      pkgs.rofi
      pkgs.systemd
    ];
    text = ''
            jq_s="$(systemctl --user is-active jquake.service 2>/dev/null || true)"
            if [ "$jq_s" = "active" ]; then
              toggle_label="JQuake [$jq_s] │ 停止"
            else
              toggle_label="JQuake [$jq_s] │ 開始"
            fi

            menu="$(cat <<EOF
      JQuake [$jq_s] │ ウィンドウを開く
      JQuake │ 再起動 (3ユニット)
      $toggle_label
      JQuake │ 状態・ログ表示
      EOF
            )"

            choice="$(printf '%s\n' "$menu" | ${rofiBin} -dmenu -i -p 'JQuake' || true)"
            [ -n "$choice" ] || exit 0

            case "$choice" in
              *"ウィンドウを開く")
                exec ${lib.getExe jquakeOpen}
                ;;
              *"再起動"*)
                systemctl --user reset-failed stalonetray-jquake.service jquake.service jquake-hypr-alert.service >/dev/null 2>&1 || true
                systemctl --user restart stalonetray-jquake.service jquake.service jquake-hypr-alert.service
                ;;
              *"停止")
                systemctl --user stop jquake.service jquake-hypr-alert.service stalonetray-jquake.service
                ;;
              *"開始")
                systemctl --user reset-failed stalonetray-jquake.service jquake.service jquake-hypr-alert.service >/dev/null 2>&1 || true
                systemctl --user start stalonetray-jquake.service jquake.service jquake-hypr-alert.service
                ;;
              *"状態・ログ表示")
                exec ${ghosttyBin} -e ${pkgs.bash}/bin/bash -lc "systemctl --user status jquake stalonetray-jquake jquake-hypr-alert --no-pager; echo; journalctl --user -u jquake -u stalonetray-jquake -u jquake-hypr-alert -n 30 --no-pager; printf '\n[Enter で閉じる] '; IFS= read -r _ || true"
                ;;
            esac
    '';
  };

  servicesMenu = pkgs.writeShellApplication {
    name = "services-menu";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.ghostty
      pkgs.rofi
      pkgs.systemd
      pkgs.nemo-with-extensions
      hyprExec
    ];
    text = ''
            u_state() { systemctl --user is-active "$1" 2>/dev/null || true; }
            s_state() { systemctl is-active "$1" 2>/dev/null || true; }
            toggle_verb() { if [ "$1" = "active" ]; then printf '停止'; else printf '開始'; fi; }
            run_term() {
              local cmd="$1"
              ${ghosttyBin} -e ${pkgs.bash}/bin/bash -lc "$cmd; printf '\n[Enter で閉じる] '; IFS= read -r _ || true"
            }

            t3_s="$(u_state t3code.service)"
            uc_s="$(u_state uniclipd.service)"
            lm_s="$(u_state lan-mouse.service)"
            td_s="$(u_state taildrop-receive.service)"
            ct_s="$(u_state cliphist-text.service)"
            ci_s="$(u_state cliphist-image.service)"
            ts_s="$(s_state tailscaled.service)"
            if [ "$ts_s" = "active" ]; then
              ts_b="$(${pkgs.tailscale}/bin/tailscale status --json --peers=false 2>/dev/null | ${pkgs.jq}/bin/jq -r '.BackendState // empty' 2>/dev/null || true)"
              [ -n "$ts_b" ] && ts_s="$ts_s / $ts_b"
            fi
            rb_s="$(s_state restic-backups-home.service)"
            rt_s="$(s_state restic-backups-home.timer)"

            menu="$(cat <<EOF
      T3 Code [$t3_s] │ 再起動
      T3 Code [$t3_s] │ $(toggle_verb "$t3_s")
      T3 Code │ Web UI を開く (127.0.0.1:3773)
      T3 Code │ ペアリング URL / QR 発行 (t3 pair)
      UniClipboard [$uc_s] │ 再起動
      UniClipboard [$uc_s] │ $(toggle_verb "$uc_s")
      UniClipboard │ GUI を開く
      LAN Mouse [$lm_s] │ 再起動
      LAN Mouse [$lm_s] │ $(toggle_verb "$lm_s")
      LAN Mouse │ GUI を開く
      Taildrop Receive [$td_s] │ 再起動
      Taildrop Receive [$td_s] │ $(toggle_verb "$td_s")
      Taildrop │ ~/Downloads を Nemo で開く
      Cliphist [t:$ct_s i:$ci_s] │ 再起動
      Cliphist │ 履歴メニューを開く
      Tailscale [$ts_s] │ Trayscale GUI を開く
      Tailscale │ 状態・IP確認 (tailscale status)
      Tailscale │ デーモン再起動 (sudo)
      Restic [$rb_s / timer:$rt_s] │ 状態 (backup status)
      Restic │ ログ表示 (backup log)
      Restic │ 今すぐバックアップ (sudo backup run)
      EOF
            )"

            choice="$(printf '%s\n' "$menu" | ${rofiBin} -dmenu -i -p 'サービス管理' || true)"
            [ -n "$choice" ] || exit 0

            case "$choice" in
              *"T3 Code"*"再起動")
                systemctl --user restart t3code.service
                ;;
              *"T3 Code"*"開始")
                systemctl --user start t3code.service
                ;;
              *"T3 Code"*"停止")
                systemctl --user stop t3code.service
                ;;
              *"T3 Code"*"Web UI"*)
                exec ${hyprExecBin} t3code-open-web
                ;;
              *"T3 Code"*"t3 pair"*)
                run_term "t3 pair"
                ;;
              *"UniClipboard"*"再起動")
                systemctl --user restart uniclipd.service
                ;;
              *"UniClipboard"*"開始")
                systemctl --user start uniclipd.service
                ;;
              *"UniClipboard"*"停止")
                systemctl --user stop uniclipd.service
                ;;
              *"UniClipboard"*"GUI を開く")
                exec ${hyprExecBin} uniclipboard
                ;;
              *"LAN Mouse"*"再起動")
                systemctl --user restart lan-mouse.service
                ;;
              *"LAN Mouse"*"開始")
                systemctl --user start lan-mouse.service
                ;;
              *"LAN Mouse"*"停止")
                systemctl --user stop lan-mouse.service
                ;;
              *"LAN Mouse"*"GUI を開く")
                exec ${hyprExecBin} lan-mouse
                ;;
              *"Taildrop Receive"*"再起動")
                systemctl --user restart taildrop-receive.service
                ;;
              *"Taildrop Receive"*"開始")
                systemctl --user start taildrop-receive.service
                ;;
              *"Taildrop Receive"*"停止")
                systemctl --user stop taildrop-receive.service
                ;;
              *"Taildrop"*"Nemo"*)
                exec ${hyprExecBin} "${nemoBin}" "$HOME/Downloads"
                ;;
              *"Cliphist"*"再起動")
                systemctl --user restart cliphist-text.service cliphist-image.service
                ;;
              *"Cliphist"*"履歴メニューを開く")
                exec ${hyprExecBin} clipboard-history
                ;;
              *"Tailscale"*"Trayscale"*)
                exec ${hyprExecBin} trayscale
                ;;
              *"Tailscale"*"tailscale status"*)
                run_term "tailscale status"
                ;;
              *"Tailscale"*"sudo"*)
                run_term "sudo systemctl restart tailscaled.service && tailscale status"
                ;;
              *"Restic"*"backup status"*)
                run_term "backup status"
                ;;
              *"Restic"*"backup log"*)
                run_term "backup log"
                ;;
              *"Restic"*"sudo backup run"*)
                run_term "sudo backup run"
                ;;
            esac
    '';
  };

  # Searchable / clickable cheatsheet (rofi -dmenu).
  # - keys only → notify-send (no key injection)
  # - run + mode=term → Ghostty interactive shell
  # - run + mode=exec → hypr-exec (Hyprland hl.dsp.exec_cmd)
  # - run + mode=show → Ghostty shows command; does not run (dangerous)
  cheatsheetEntries = lib.flatten (
    import ./cheatsheet-data.nix {
      inherit
        lib
        config
        pkgs
        colorshellBin
        ghosttyBin
        rofiBin
        hyprctlBin
        hyprpickerBin
        hyprExecBin
        capsomniaPkg
        brightnessctl
        yaziBin
        nemoBin
        btopBin
        nmtuiBin
        screenshotBin
        servicesMenu
        toggleKeepScreenOn
        ntpSync
        jquakeOpen
        jquakeToggle
        jquakeMenu
        inputSection
        powerSection
        isChromebook
        ;
    }
  );

  cheatsheetDisplay =
    e:
    let
      body = if e ? keys then "${e.keys}  →  ${e.label}" else e.label;
      suffix = if e ? run then if (e.mode or "") == "show" then "  [確認]" else "  [実行]" else "";
    in
    "${e.section} │ ${body}${suffix}";

  cheatsheetJson = pkgs.writeText "hyprland-cheatsheet.json" (
    builtins.toJSON (
      map (e: {
        display = cheatsheetDisplay e;
        run = e.run or null;
        mode = e.mode or null;
        keys = e.keys or null;
        inherit (e) label;
      }) cheatsheetEntries
    )
  );

  # ghostty -e takes a single argv; command text arrives via CHEAT_RUN.
  cheatsheetTerm = pkgs.writeShellScript "hyprland-cheatsheet-term" ''
    set -eu
    exec ${pkgs.bash}/bin/bash -ic \
      "$CHEAT_RUN; printf '\n[Enter で閉じる] '; read -r _"
  '';
  cheatsheetShow = pkgs.writeShellScript "hyprland-cheatsheet-show" ''
    set -eu
    exec ${pkgs.bash}/bin/bash -ic \
      "printf '実行しません（手で入力してください）:\n  %s\n\n' \"$CHEAT_RUN\"; read -r _"
  '';

  showCheatsheet = pkgs.writeShellScript "hyprland-cheatsheet" ''
    set -eu
    export PATH="${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.jq
        pkgs.libnotify
        pkgs.rofi
        pkgs.ghostty
        pkgs.bash
        hyprExec
      ]
    }:$PATH"
    data="${cheatsheetJson}"
    choice=$(
      jq -r '.[].display' "$data" \
        | ${rofiBin} -dmenu -i -p 'チートシート' -no-custom
    ) || exit 0
    [ -n "$choice" ] || exit 0

    entry=$(jq -c --arg c "$choice" '.[] | select(.display == $c)' "$data")
    [ -n "$entry" ] || exit 0

    run=$(jq -r '.run // empty' <<<"$entry")
    mode=$(jq -r '.mode // empty' <<<"$entry")
    keys=$(jq -r '.keys // empty' <<<"$entry")
    label=$(jq -r '.label' <<<"$entry")

    if [ -z "$run" ]; then
      if [ -n "$keys" ]; then
        notify-send -a cheatsheet "$keys" "$label"
      else
        notify-send -a cheatsheet "チートシート" "$label"
      fi
      exit 0
    fi

    case "$mode" in
      exec)
        exec ${hyprExecBin} "${pkgs.bash}/bin/bash" -c "$run"
        ;;
      show)
        export CHEAT_RUN="$run"
        exec ${ghosttyBin} -e ${cheatsheetShow}
        ;;
      term|*)
        export CHEAT_RUN="$run"
        exec ${ghosttyBin} -e ${cheatsheetTerm}
        ;;
    esac
  '';
in
{
  imports = [
    inputs.colorshell.homeManagerModules.default
  ];

  home.packages = [
    pkgs.hypridle
    pkgs.hyprpicker
    pkgs.hyprshot
    pkgs.satty
    pkgs.brightnessctl
    pkgs.playerctl
    pkgs.jq
    hyprExec
    snipOverlayPkg
    screenshotBin
    jquakeOpen
    jquakeToggle
    jquakeMenu
    servicesMenu
    ntpSync
    toggleKeepScreenOn
    openFlakeUpdate
    agentRunStatus
    pkgs.hyprshell
  ];

  # Hyprshell (Windows-style Alt+Tab window switcher with live previews; registers binds via Hyprland Lua IPC).
  xdg.configFile."hyprshell/config.toml".text = ''
    version = 5

    [windows]
    scale = 8.5
    items_per_row = 5

    [windows.switch]
    modifier = "alt"
    filter_by = []
    switch_workspaces = false
    live_preview = true
  '';

  systemd.user.services.hyprshell = {
    Unit = {
      Description = "Hyprshell Window Switcher Daemon";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      ConditionEnvironment = "XDG_CURRENT_DESKTOP=Hyprland";
      StartLimitIntervalSec = 30;
      StartLimitBurst = 5;
    };
    Service = {
      ExecStart = "${lib.getExe pkgs.hyprshell} -c %h/.config/hyprshell/config.toml run";
      Environment = [ "HYPRSHELL_EXPERIMENTAL=1" ];
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };

  # Unified Rofi Polkit authentication agent managed under UWSM graphical-session.target.
  systemd.user.services.rofi-polkit-agent = {
    Unit = {
      Description = "Rofi Polkit Authentication Agent (cmd-polkit)";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      ConditionEnvironment = "XDG_CURRENT_DESKTOP=Hyprland";
      StartLimitIntervalSec = 30;
      StartLimitBurst = 3;
    };
    Service = {
      ExecStart = "${lib.getExe pkgs.cmd-polkit} -s -c ${lib.getExe' pkgs.rofi-prompt "rofi-polkit"}";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };

  wayland.windowManager.hyprland = {
    enable = true;
    package = null; # Provided by NixOS programs.hyprland
    portalPackage = null; # Provided by NixOS xdg.portal
    systemd.enable = false; # UWSM manages graphical-session.target
    xwayland.enable = true;

    settings = {
      monitor = {
        output = "";
        mode = "preferred";
        position = "auto";
        scale = 1;
      };

      config = {
        general = {
          gaps_in = 3;
          gaps_out = 4;
          border_size = 2;
          resize_on_border = true;
          allow_tearing = false;
          layout = "dwindle";
          col = {
            active_border = {
              colors = [
                "rgba(${p.accentHex}ee)"
                "rgba(${p.accentAltHex}ee)"
              ];
              angle = 45;
            };
            inactive_border = "rgba(${p.borderHex}aa)";
            nogroup_border = "rgba(${p.borderHex}aa)";
            nogroup_border_active = "rgba(${p.warningHex}ee)";
          };
        };

        decoration = {
          rounding = theme.radius.window;
          rounding_power = 2;
          active_opacity = 1.0;
          inactive_opacity = 0.96;
          shadow = {
            enabled = true;
            range = 18;
            render_power = 3;
            offset = [
              0
              4
            ];
            color = "rgba(05080d66)";
          };
          blur = {
            enabled = true;
            size = 6;
            passes = 2;
            new_optimizations = true;
            vibrancy = 0.16;
          };
        };

        animations = {
          enabled = true;
        };

        dwindle = {
          preserve_split = true;
          smart_resizing = true;
        };

        group = {
          col = {
            border_active = "rgba(${p.accentHex}ee)";
            border_inactive = "rgba(${p.borderHex}aa)";
            border_locked_active = "rgba(${p.warningHex}ee)";
            border_locked_inactive = "rgba(${p.borderHex}aa)";
          };
          groupbar = {
            enabled = true;
            font_family = theme.font.mono;
            font_size = 11;
            height = 22;
            indicator_height = 2;
            rounding = 6;
            gaps_in = 4;
            gaps_out = 4;
            col = {
              active = "rgba(${p.accentSoftHex}ee)";
              inactive = "rgba(${p.surfaceHex}dd)";
              locked_active = "rgba(${p.warningHex}44)";
              locked_inactive = "rgba(${p.surfaceHex}dd)";
            };
            text_color = "rgb(${p.fgHex})";
            text_color_inactive = "rgb(${p.fgMutedHex})";
          };
        };

        input = {
          kb_layout = "jp";
          kb_options = "caps:none";
          numlock_by_default = true;
          follow_mouse = 1;
          sensitivity = 0;
          touchpad = {
            natural_scroll = false;
            tap_to_click = true;
            clickfinger_behavior = true;
            disable_while_typing = false;
          }
          // lib.optionalAttrs (!isChromebook) {
            scroll_factor = 0.6;
          };
        };

        misc = {
          disable_hyprland_logo = true;
          disable_splash_rendering = true;
          force_default_wallpaper = 0;
          background_color = "rgb(${p.bgHex})";
          focus_on_activate = true;
          mouse_move_enables_dpms = true;
          key_press_enables_dpms = true;
          animate_manual_resizes = true;
          animate_mouse_windowdragging = true;
          bell_sound = "none";
        };

        binds = {
          movefocus_cycles_fullscreen = true;
          movefocus_cycles_groupfirst = true;
          allow_pin_fullscreen = true;
        };

        layers = {
          allow_new_top_layers_over_existing_fullscreen = true;
        };

        xwayland = {
          force_zero_scaling = true;
        };
      };

      gesture = [
        {
          fingers = 3;
          direction = "horizontal";
          action = "workspace";
        }
      ];

      window_rule = [
        # Standard Hyprland rules: ignore unsolicited maximize events (except ONLYOFFICE so its titlebar maximize button works) and XWayland ghost drags.
        {
          name = "suppress-maximize-events";
          match = {
            class = "negative:^(ONLYOFFICE)$";
          };
          suppress_event = "maximize";
        }
        {
          name = "fix-xwayland-drags";
          match = {
            class = "^$";
            title = "^$";
            xwayland = true;
            float = true;
            fullscreen = false;
            pin = false;
          };
          no_focus = true;
        }
        {
          name = "showmethekey-gtk";
          match = {
            class = "^(showmethekey-gtk)$";
          };
          float = true;
          pin = true;
          border_size = 0;
        }
        {
          name = "showmethekey-alynx";
          match = {
            class = "^(one\\.alynx\\.showmethekey)$";
          };
          float = true;
          pin = true;
        }
        {
          name = "satty-float";
          match = {
            class = "^(com\\.gabm\\.satty)$";
          };
          float = true;
        }
        {
          name = "portal-dialogs";
          match = {
            class = "^(xdg-desktop-portal-gtk)$";
          };
          float = true;
        }
        {
          # Bypass compositor blur/shadow/animation and enable immediate tearing flips
          # (when `general.allow_tearing = true` in performance mode) for lowest input lag.
          name = "gaming-low-latency";
          match = {
            class = "(?i)^(steam_app_.*|genshinimpact\\.exe|gamescope)$";
          };
          immediate = true;
          no_blur = true;
          no_shadow = true;
          no_anim = true;
          opaque = true;
          content = "game";
        }
      ];

      layer_rule = [
        {
          name = "rofi-frosted";
          match = {
            namespace = "^rofi$";
          };
          blur = true;
          ignore_alpha = 0.2;
          animation = "popin 92%";
        }
        {
          name = "snip-overlay-no-anim";
          match = {
            namespace = "^snip-overlay$";
          };
          no_anim = true;
        }
      ];
    };

    extraConfig = ''
      -- Cursor theme/size (from lib/theme.nix) & Colorshell wallpaper directory
      hl.env("XCURSOR_THEME", ${builtins.toJSON theme.cursor.name})
      hl.env("XCURSOR_SIZE", ${builtins.toJSON cursorSizeStr})
      hl.env("HYPRCURSOR_SIZE", ${builtins.toJSON cursorSizeStr})
      ${lib.optionalString theme.cursor.hyprcursor ''hl.env("HYPRCURSOR_THEME", ${builtins.toJSON theme.cursor.name})''}
      hl.env("WALLPAPERS", os.getenv("HOME") .. "/wallpapers")

      -- Curves & fluid motion (Hyprland 0.57+ Lua animation spec)
      hl.curve("easeOutQuint", { type = "bezier", points = { { 0.23, 1 }, { 0.32, 1 } } })
      hl.curve("smoothOut",    { type = "bezier", points = { { 0.16, 1 }, { 0.30, 1 } } })
      hl.curve("almostLinear", { type = "bezier", points = { { 0.5, 0.5 }, { 0.75, 1 } } })
      hl.curve("quick",        { type = "bezier", points = { { 0.15, 0 }, { 0.1, 1 } } })
      hl.curve("snappy",       { type = "spring", mass = 1, stiffness = 260, damping = 26 })

      hl.animation({ leaf = "global",           enabled = true, speed = 8,    bezier = "easeOutQuint" })
      hl.animation({ leaf = "border",           enabled = true, speed = 4.5,  bezier = "easeOutQuint" })
      hl.animation({ leaf = "windows",          enabled = true, speed = 4.5,  spring = "snappy" })
      hl.animation({ leaf = "windowsIn",        enabled = true, speed = 4.0,  spring = "snappy", style = "popin 88%" })
      hl.animation({ leaf = "windowsOut",       enabled = true, speed = 1.6,  bezier = "quick",  style = "popin 88%" })
      hl.animation({ leaf = "fadeIn",           enabled = true, speed = 1.8,  bezier = "almostLinear" })
      hl.animation({ leaf = "fadeOut",          enabled = true, speed = 1.5,  bezier = "almostLinear" })
      hl.animation({ leaf = "fade",             enabled = true, speed = 2.8,  bezier = "quick" })
      hl.animation({ leaf = "layers",           enabled = true, speed = 3.6,  bezier = "smoothOut" })
      hl.animation({ leaf = "layersIn",         enabled = true, speed = 3.6,  bezier = "smoothOut", style = "fade" })
      hl.animation({ leaf = "layersOut",        enabled = true, speed = 1.6,  bezier = "quick",     style = "fade" })
      hl.animation({ leaf = "fadeLayersIn",     enabled = true, speed = 1.8,  bezier = "almostLinear" })
      hl.animation({ leaf = "fadeLayersOut",    enabled = true, speed = 1.4,  bezier = "almostLinear" })
      hl.animation({ leaf = "workspaces",       enabled = true, speed = 3.2,  bezier = "smoothOut", style = "slide" })
      hl.animation({ leaf = "specialWorkspace", enabled = true, speed = 3.4,  bezier = "smoothOut", style = "slidevert" })

      -- Session startup hooks (Colorshell, Polkit, Hyprpaper, Hyprsunset, Hypridle, Cliphist run via systemd user units)
      hl.on("hyprland.start", function()
        hl.exec_cmd("fcitx5 -d --replace")
      end)

      -- External http(s) opens mark existing Vivaldi urgent; jump straight to it.
      hl.on("window.urgent", function(win)
        if win and win.class == "vivaldi-stable" then
          pcall(hl.dispatch, hl.dsp.focus({ window = "class:^vivaldi-stable$" }))
        end
      end)

      local mod = "SUPER"

      -- Core applications, Colorshell launcher & panels
      hl.bind(mod .. " + Return",    hl.dsp.exec_cmd(${builtins.toJSON ghosttyBin}))
      hl.bind("CTRL + ALT + T",      hl.dsp.exec_cmd(${builtins.toJSON ghosttyBin}))
      hl.bind(mod .. " + D",         hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} runner"}), { dont_inhibit = true })
      hl.bind("ALT + Space",         hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} runner"}), { dont_inhibit = true })
      hl.bind(mod .. " + SHIFT + D", hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} toggle -w apps-drawer"}), { dont_inhibit = true })
      hl.bind(mod .. " + Shift_L",   hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} toggle -w apps-drawer"}), { release = true, dont_inhibit = true })
      hl.bind(mod .. " + Shift_R",   hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} toggle -w apps-drawer"}), { release = true, dont_inhibit = true })
      hl.bind("SHIFT + Super_L",     hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} toggle -w apps-drawer"}), { release = true, dont_inhibit = true })
      hl.bind("SHIFT + Super_R",     hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} toggle -w apps-drawer"}), { release = true, dont_inhibit = true })
      hl.bind(mod .. " + W",         hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} runner -t \"#\""}), { dont_inhibit = true })
      ${lib.optionalString config.mitac.xLikesWallpaper.enable ''
        hl.bind(mod .. " + SHIFT + W", hl.dsp.exec_cmd(${builtins.toJSON "${lib.getExe config.mitac.xLikesWallpaper.package} toggle"}), { dont_inhibit = true })
      ''}
      hl.bind(mod .. " + I",         hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} toggle -w control-center"}), { dont_inhibit = true })
      hl.bind(mod .. " + M",         hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} toggle -w center-window"}), { dont_inhibit = true })
      hl.bind(mod .. " + X",         hl.dsp.exec_cmd(${builtins.toJSON "${colorshellBin} toggle -w logout-menu"}), { dont_inhibit = true })
      hl.bind(mod .. " + P",         hl.dsp.exec_cmd(${builtins.toJSON "${rofiRunner}"}), { dont_inhibit = true })
      hl.bind(mod .. " + N",         hl.dsp.exec_cmd(${builtins.toJSON (lib.getExe newWorkspace)}), { dont_inhibit = true })
      hl.bind(mod .. " + SHIFT + N", hl.dsp.exec_cmd(${builtins.toJSON "${lib.getExe newWorkspace} --move"}), { dont_inhibit = true })
      hl.bind(mod .. " + E",         hl.dsp.exec_cmd(${builtins.toJSON openYazi}))
      hl.bind(mod .. " + SHIFT + E", hl.dsp.exec_cmd(${builtins.toJSON nemoBin}))
      hl.bind(mod .. " + V",         hl.dsp.exec_cmd("clipboard-history"))
      hl.bind(mod .. " + L",         hl.dsp.exec_cmd(${builtins.toJSON "${lockOnceCmd}"}))
      hl.bind(mod .. " + slash",     hl.dsp.exec_cmd(${builtins.toJSON "${showCheatsheet}"}), { dont_inhibit = true })
      hl.bind(mod .. " + question",  hl.dsp.exec_cmd(${builtins.toJSON "${showCheatsheet}"}), { dont_inhibit = true })

      -- Window management
      hl.bind(mod .. " + Q",           hl.dsp.window.close(), { dont_inhibit = true })
      hl.bind(mod .. " + SHIFT + Q",   hl.dsp.window.close(), { dont_inhibit = true })
      hl.bind(mod .. " + F",           hl.dsp.window.fullscreen({ mode = 0 }))
      hl.bind(mod .. " + SHIFT + F",   hl.dsp.window.fullscreen({ mode = 1 }))
      hl.bind(mod .. " + SHIFT + Space", hl.dsp.window.float({ action = "toggle" }))
      hl.bind(mod .. " + C",           hl.dsp.window.center())
      hl.bind(mod .. " + B",           hl.dsp.layout("togglesplit"))
      hl.bind(mod .. " + ALT + P",     hl.dsp.window.pseudo())
      hl.bind(mod .. " + R",           hl.dsp.submap("resize"))

      -- Reverse-layer translucent overlay & opacity controls:
      -- The overlay window (e.g. video/browser) stays 100% opaque fullscreen at the bottom
      -- of the floating stack (`no_focus` click-through), while foreground working windows
      -- float above it at their exact tiled geometry with translucent opacity (default 60%).
      -- While typing, foreground opacity temporarily increases (+20%, max 95%, e.g. 60% -> 80%)
      -- for sharp text contrast, then returns to idle opacity after 1.5s.
      -- State is tracked with static Hyprland tags (`overlay`, `overlay_hidden`, `overlay_tiled`,
      -- `overlay_fg`, `overlay_fg_tiled`, `overlay_fs_*`, `overlay_fsc_*`, `alpha_10`..`alpha_95`)
      -- so reloads never lose track.
      local overlay_tag = "overlay"
      local overlay_hidden_tag = "overlay_hidden"
      local overlay_tiled_tag = "overlay_tiled"
      local overlay_fg_tag = "overlay_fg"
      local overlay_fg_tiled_tag = "overlay_fg_tiled"
      local overlay_fs_modes = { 1, 2, 3 }
      local overlay_fg_alpha = 60
      local overlay_typing_delta = 20
      local overlay_typing_idle_ms = 1500
      local overlay_autofade_enabled = true
      local overlay_show_bar_icon = true
      local translucent_default_alpha = 60
      local alpha_steps = { 10, 15, 20, 25, 30, 35, 40, 45, 50, 55, 60, 65, 70, 75, 80, 85, 90, 95 }
      local overlay_saved_geom = {}
      local is_typing = false
      local typing_timer = nil

      local overlay_runtime_dir = os.getenv("XDG_RUNTIME_DIR") or "/tmp"
      local overlay_status_path = overlay_runtime_dir .. "/hypr-overlay-status.json"
      local overlay_config_dir = (os.getenv("XDG_CONFIG_HOME") or ((os.getenv("HOME") or "") .. "/.config")) .. "/hypr"
      local overlay_prefs_path = overlay_config_dir .. "/overlay-prefs.json"

      local function json_escape(str)
        if not str then
          return ""
        end
        return tostring(str)
          :gsub("\\", "\\\\")
          :gsub('"', '\\"')
          :gsub("\n", "\\n")
          :gsub("\r", "\\r")
          :gsub("\t", "\\t")
      end

      local function atomic_write_file(path, content)
        local tmp = path .. ".tmp"
        local f = io.open(tmp, "w")
        if not f then
          return false
        end
        f:write(content)
        f:close()
        os.rename(tmp, path)
        return true
      end

      local function load_overlay_prefs()
        local f = io.open(overlay_prefs_path, "r")
        if not f then
          return
        end
        local content = f:read("*a") or ""
        f:close()
        local fg = tonumber(content:match('"fg_alpha"%s*:%s*(%d+)'))
        if fg and fg >= 20 and fg <= 95 then
          overlay_fg_alpha = fg
        end
        local delta = tonumber(content:match('"typing_delta"%s*:%s*(%d+)'))
        if delta and delta >= 0 and delta <= 50 then
          overlay_typing_delta = delta
        end
        local idle = tonumber(content:match('"typing_idle_ms"%s*:%s*(%d+)'))
        if idle and idle >= 300 and idle <= 10000 then
          overlay_typing_idle_ms = idle
        end
        local af = content:match('"autofade"%s*:%s*(%a+)')
        if af == "true" then
          overlay_autofade_enabled = true
        elseif af == "false" then
          overlay_autofade_enabled = false
        end
        local sbi = content:match('"show_bar_icon"%s*:%s*(%a+)')
        if sbi == "true" then
          overlay_show_bar_icon = true
        elseif sbi == "false" then
          overlay_show_bar_icon = false
        end
      end

      local function save_overlay_prefs()
        local json = string.format(
          '{"fg_alpha":%d,"typing_delta":%d,"typing_idle_ms":%d,"autofade":%s,"show_bar_icon":%s}\n',
          overlay_fg_alpha,
          overlay_typing_delta,
          overlay_typing_idle_ms,
          overlay_autofade_enabled and "true" or "false",
          overlay_show_bar_icon and "true" or "false"
        )
        atomic_write_file(overlay_prefs_path, json)
      end

      load_overlay_prefs()

      hl.window_rule({
        name = "translucent-overlay",
        match = { tag = overlay_tag },
        opacity = "1.00 override 1.00 override 1.00 override",
        no_blur = true,
        no_shadow = true,
        border_size = 0,
        rounding = 0,
        no_focus = true,
        no_follow_mouse = true,
        no_initial_focus = true,
      })

      hl.window_rule({
        name = "translucent-overlay-fg",
        match = { tag = overlay_fg_tag },
        no_blur = true,
      })

      for _, pct in ipairs(alpha_steps) do
        local v = string.format("%.2f", pct / 100)
        hl.window_rule({
          name = "translucent-alpha-" .. pct,
          match = { tag = "alpha_" .. pct },
          opacity = v .. " override " .. v .. " override " .. v .. " override",
          no_blur = true,
        })
      end

      local function window_has_tag(w, name)
        if not w or not w.tags then
          return false
        end
        for _, t in ipairs(w.tags) do
          if t == name then
            return true
          end
        end
        return false
      end

      local function find_windows_with_tag(tag_name)
        local result = {}
        for _, w in ipairs(hl.get_windows() or {}) do
          if window_has_tag(w, tag_name) then
            table.insert(result, w)
          end
        end
        return result
      end

      local function get_visible_overlays()
        local result = {}
        for _, w in ipairs(hl.get_windows() or {}) do
          if window_has_tag(w, overlay_tag) and not window_has_tag(w, overlay_hidden_tag) then
            table.insert(result, w)
          end
        end
        return result
      end

      local function clamp_alpha_step(pct, min_pct, max_pct)
        local clamped = math.max(min_pct, math.min(max_pct, pct))
        local snapped = math.floor((clamped + 2.5) / 5) * 5
        return math.max(min_pct, math.min(max_pct, snapped))
      end

      local function current_fg_alpha()
        if is_typing and overlay_autofade_enabled then
          return clamp_alpha_step(overlay_fg_alpha + overlay_typing_delta, 20, 95)
        end
        return clamp_alpha_step(overlay_fg_alpha, 20, 95)
      end

      local function write_overlay_status()
        local all_overlays = find_windows_with_tag(overlay_tag)
        local active = #all_overlays > 0
        local hidden = false
        local title = ""
        if active then
          title = all_overlays[1].title or ""
          hidden = true
          for _, ov in ipairs(all_overlays) do
            if not window_has_tag(ov, overlay_hidden_tag) then
              hidden = false
              title = ov.title or title
              break
            end
          end
        end
        local json = string.format(
          '{"active":%s,"hidden":%s,"title":"%s","fg_alpha":%d,"typing_delta":%d,"typing_idle_ms":%d,"autofade":%s,"typing":%s,"effective_alpha":%d,"show_bar_icon":%s}\n',
          active and "true" or "false",
          hidden and "true" or "false",
          json_escape(title),
          overlay_fg_alpha,
          overlay_typing_delta,
          overlay_typing_idle_ms,
          overlay_autofade_enabled and "true" or "false",
          (is_typing and overlay_autofade_enabled) and "true" or "false",
          current_fg_alpha(),
          overlay_show_bar_icon and "true" or "false"
        )
        atomic_write_file(overlay_status_path, json)
      end

      local function workspace_selector(ws)
        if not ws then
          return nil
        end
        if ws.addressable_name and ws.addressable_name ~= "" then
          return ws.addressable_name
        end
        if ws.id then
          return ws.id
        end
        return ws.name
      end

      local function get_monitor_logical_box(mon)
        if not mon then
          mon = hl.get_active_monitor()
        end
        if not mon then
          return 0, 0, 1920, 1080
        end
        local scale = (mon.scale and mon.scale > 0) and mon.scale or 1
        local width = math.floor(mon.width / scale + 0.5)
        local height = math.floor(mon.height / scale + 0.5)
        if mon.transform and (mon.transform % 2 == 1) then
          width, height = height, width
        end
        return mon.x or 0, mon.y or 0, width, height
      end

      local function fit_overlay_fullscreen(w, mon)
        local x, y, width, height = get_monitor_logical_box(mon or w.monitor)
        hl.dispatch(hl.dsp.window.resize({ x = width, y = height, window = w }))
        hl.dispatch(hl.dsp.window.move({ x = x, y = y, window = w }))
      end

      local function push_overlays_to_bottom()
        for _, ov in ipairs(get_visible_overlays()) do
          hl.dispatch(hl.dsp.window.alter_zorder({ mode = "bottom", window = ov }))
        end
      end

      local function focus_underlying_window(exclude_window)
        local ws = hl.get_active_workspace()
        if not ws then
          return
        end
        local best = nil
        for _, other in ipairs(hl.get_windows() or {}) do
          if
            other.address ~= exclude_window.address
            and other.workspace
            and other.workspace.name == ws.name
            and not window_has_tag(other, overlay_tag)
            and not other.pinned
          then
            if
              not best
              or (other.focus_history_id or 999999) < (best.focus_history_id or 999999)
            then
              best = other
            end
          end
        end
        if best then
          hl.dispatch(hl.dsp.focus({ window = best }))
        end
      end

      local function window_alpha(w)
        if not w or not w.tags then
          return 100
        end
        for _, pct in ipairs(alpha_steps) do
          if window_has_tag(w, "alpha_" .. pct) then
            return pct
          end
        end
        return 100
      end

      local function set_window_alpha(w, pct)
        if not w then
          return
        end
        local target_tag = (pct < 100) and ("alpha_" .. pct) or nil
        for _, step in ipairs(alpha_steps) do
          local tag = "alpha_" .. step
          if tag ~= target_tag and window_has_tag(w, tag) then
            hl.dispatch(hl.dsp.window.tag({ tag = "-" .. tag, window = w }))
          end
        end
        if target_tag and not window_has_tag(w, target_tag) then
          hl.dispatch(hl.dsp.window.tag({ tag = "+" .. target_tag, window = w }))
        end
      end

      local function apply_fg_alpha_all()
        local pct = current_fg_alpha()
        for _, w in ipairs(find_windows_with_tag(overlay_fg_tag)) do
          set_window_alpha(w, pct)
        end
      end

      local function stop_typing_timer()
        is_typing = false
        if typing_timer then
          pcall(function()
            typing_timer:set_enabled(false)
          end)
        end
      end

      local function on_typing_idle()
        if typing_timer then
          pcall(function()
            typing_timer:set_enabled(false)
          end)
        end
        if not is_typing then
          return
        end
        is_typing = false
        if #get_visible_overlays() > 0 then
          apply_fg_alpha_all()
        end
        write_overlay_status()
      end

      local function reset_typing_timer()
        if typing_timer then
          local ok = pcall(function()
            typing_timer:set_timeout(overlay_typing_idle_ms)
            typing_timer:set_enabled(true)
          end)
          if ok then
            return
          end
        end
        typing_timer = hl.timer(on_typing_idle, {
          timeout = overlay_typing_idle_ms,
          type = "repeat",
        })
      end

      local function promote_workspace_windows(ws)
        if not ws then
          return
        end
        local to_float = {}
        local fg_windows = {}
        for _, w in ipairs(hl.get_windows() or {}) do
          if
            w.workspace
            and w.workspace.name == ws.name
            and not window_has_tag(w, overlay_tag)
            and not window_has_tag(w, overlay_hidden_tag)
            and not w.pinned
          then
            table.insert(fg_windows, w)
            if not w.floating and not window_has_tag(w, overlay_fg_tiled_tag) then
              local ax = w.at and (w.at.x or w.at[1])
              local ay = w.at and (w.at.y or w.at[2])
              local sw = w.size and (w.size.x or w.size[1])
              local sh = w.size and (w.size.y or w.size[2])
              table.insert(to_float, { win = w, x = ax, y = ay, w = sw, h = sh })
            end
          end
        end

        for _, item in ipairs(to_float) do
          hl.dispatch(hl.dsp.window.tag({ tag = "+" .. overlay_fg_tiled_tag, window = item.win }))
          hl.dispatch(hl.dsp.window.float({ action = "set", window = item.win }))
          if item.w and item.h then
            hl.dispatch(hl.dsp.window.resize({ x = item.w, y = item.h, window = item.win }))
          end
          if item.x and item.y then
            hl.dispatch(hl.dsp.window.move({ x = item.x, y = item.y, window = item.win }))
          end
        end

        local pct = current_fg_alpha()
        for _, w in ipairs(fg_windows) do
          if not window_has_tag(w, overlay_fg_tag) then
            hl.dispatch(hl.dsp.window.tag({ tag = "+" .. overlay_fg_tag, window = w }))
          end
          set_window_alpha(w, pct)
          hl.dispatch(hl.dsp.window.alter_zorder({ mode = "top", window = w }))
        end

        push_overlays_to_bottom()
      end

      local function demote_foreground_windows(except_ws_name)
        for _, w in ipairs(hl.get_windows() or {}) do
          local is_fg = window_has_tag(w, overlay_fg_tag)
          local is_fg_tiled = window_has_tag(w, overlay_fg_tiled_tag)
          if is_fg or is_fg_tiled then
            local keep = except_ws_name and w.workspace and w.workspace.name == except_ws_name
            if not keep then
              if is_fg then
                hl.dispatch(hl.dsp.window.tag({ tag = "-" .. overlay_fg_tag, window = w }))
                set_window_alpha(w, 100)
              end
              if is_fg_tiled then
                hl.dispatch(hl.dsp.window.tag({ tag = "-" .. overlay_fg_tiled_tag, window = w }))
                if w.floating then
                  hl.dispatch(hl.dsp.window.float({ action = "unset", window = w }))
                end
              end
            end
          end
        end
      end

      local function pop_mode_tag(w, prefix)
        local found = 0
        for _, m in ipairs(overlay_fs_modes) do
          local tag = prefix .. m
          if window_has_tag(w, tag) then
            found = m
            hl.dispatch(hl.dsp.window.tag({ tag = "-" .. tag, window = w }))
          end
        end
        return found
      end

      local function restore_overlay_window(w, ws, target_ws)
        local restore_tiled = window_has_tag(w, overlay_tiled_tag)
        local restore_fs = pop_mode_tag(w, "overlay_fs_")
        local restore_fsc = pop_mode_tag(w, "overlay_fsc_")
        local saved = overlay_saved_geom[w.address]

        set_window_alpha(w, 100)
        hl.dispatch(hl.dsp.window.tag({ tag = "-" .. overlay_tag, window = w }))
        if window_has_tag(w, overlay_hidden_tag) then
          hl.dispatch(hl.dsp.window.tag({ tag = "-" .. overlay_hidden_tag, window = w }))
        end
        if w.pinned then
          hl.dispatch(hl.dsp.window.pin({ window = w }))
        end
        if target_ws and (not w.workspace or not ws or w.workspace.name ~= ws.name) then
          hl.dispatch(hl.dsp.window.move({ workspace = target_ws, follow = false, window = w }))
        end
        if restore_tiled then
          hl.dispatch(hl.dsp.window.tag({ tag = "-" .. overlay_tiled_tag, window = w }))
          if w.floating then
            hl.dispatch(hl.dsp.window.float({ action = "unset", window = w }))
          end
        elseif saved then
          hl.dispatch(hl.dsp.window.resize({ x = saved.w, y = saved.h, window = w }))
          hl.dispatch(hl.dsp.window.move({ x = saved.x, y = saved.y, window = w }))
        end
        if restore_fs ~= 0 or restore_fsc ~= 0 then
          hl.dispatch(hl.dsp.window.fullscreen_state({
            internal = restore_fs,
            client = restore_fsc,
            action = "set",
            window = w,
          }))
        end
        overlay_saved_geom[w.address] = nil
        hl.dispatch(hl.dsp.focus({ window = w }))
      end

      local function toggle_overlay()
        local existing = find_windows_with_tag(overlay_tag)
        if #existing > 0 then
          stop_typing_timer()
          demote_foreground_windows(nil)
          local ws = hl.get_active_workspace()
          local target_ws = workspace_selector(ws)
          for _, w in ipairs(existing) do
            restore_overlay_window(w, ws, target_ws)
          end
          write_overlay_status()
          return
        end

        local w = hl.get_active_window()
        if not w then
          return
        end
        local was_tiled = not w.floating
        local orig_fs = w.fullscreen or 0
        local orig_fsc = w.fullscreen_client or 0
        if was_tiled then
          hl.dispatch(hl.dsp.window.tag({ tag = "+" .. overlay_tiled_tag, window = w }))
          overlay_saved_geom[w.address] = nil
        else
          local ax = w.at and (w.at.x or w.at[1])
          local ay = w.at and (w.at.y or w.at[2])
          local sw = w.size and (w.size.x or w.size[1])
          local sh = w.size and (w.size.y or w.size[2])
          if ax and ay and sw and sh then
            overlay_saved_geom[w.address] = { x = ax, y = ay, w = sw, h = sh }
          end
        end
        if orig_fs ~= 0 then
          hl.dispatch(hl.dsp.window.tag({ tag = "+overlay_fs_" .. orig_fs, window = w }))
        end
        if orig_fsc ~= 0 then
          hl.dispatch(hl.dsp.window.tag({ tag = "+overlay_fsc_" .. orig_fsc, window = w }))
        end
        if orig_fs ~= 0 then
          -- Release Hyprland's internal fullscreen so the window can float/pin/click-through,
          -- while keeping client fullscreen state so apps (e.g. YouTube/mpv) stay fullscreen.
          local keep_client = (orig_fsc ~= 0) and orig_fsc or orig_fs
          hl.dispatch(hl.dsp.window.fullscreen_state({
            internal = 0,
            client = keep_client,
            action = "set",
            window = w,
          }))
        end
        if was_tiled then
          hl.dispatch(hl.dsp.window.float({ action = "set", window = w }))
        end
        -- Keep the background overlay unpinned: Hyprland always renders pinned windows
        -- in a separate pass above non-pinned floating windows, so unpinned + bottom z-order
        -- is required for foreground working windows to render on top. Cross-workspace
        -- following is handled in the `workspace.active` hook below.
        if w.pinned then
          hl.dispatch(hl.dsp.window.pin({ window = w }))
        end
        fit_overlay_fullscreen(w, hl.get_active_monitor())
        hl.dispatch(hl.dsp.window.tag({ tag = "+" .. overlay_tag, window = w }))
        set_window_alpha(w, 100)
        hl.dispatch(hl.dsp.window.alter_zorder({ mode = "bottom", window = w }))

        local ws = hl.get_active_workspace()
        promote_workspace_windows(ws)
        focus_underlying_window(w)
        write_overlay_status()
      end

      local function toggle_overlay_hide()
        local hidden = find_windows_with_tag(overlay_hidden_tag)
        if #hidden > 0 then
          local ws = hl.get_active_workspace()
          local target_ws = workspace_selector(ws)
          local mon = hl.get_active_monitor()
          for _, w in ipairs(hidden) do
            if target_ws then
              hl.dispatch(hl.dsp.window.move({ workspace = target_ws, follow = false, window = w }))
            end
            if not w.floating then
              hl.dispatch(hl.dsp.window.float({ action = "set", window = w }))
            end
            if w.pinned then
              hl.dispatch(hl.dsp.window.pin({ window = w }))
            end
            fit_overlay_fullscreen(w, mon)
            hl.dispatch(hl.dsp.window.tag({ tag = "-" .. overlay_hidden_tag, window = w }))
            hl.dispatch(hl.dsp.window.alter_zorder({ mode = "bottom", window = w }))
          end
          promote_workspace_windows(ws)
          write_overlay_status()
          return
        end

        local active_overlays = find_windows_with_tag(overlay_tag)
        if #active_overlays == 0 then
          return
        end
        stop_typing_timer()
        demote_foreground_windows(nil)
        for _, w in ipairs(active_overlays) do
          if w.pinned then
            hl.dispatch(hl.dsp.window.pin({ window = w }))
          end
          hl.dispatch(hl.dsp.window.tag({ tag = "+" .. overlay_hidden_tag, window = w }))
          hl.dispatch(hl.dsp.window.move({ workspace = "special:overlay", follow = false, window = w }))
        end
        write_overlay_status()
      end

      local function set_overlay_autofade(enabled, notify)
        overlay_autofade_enabled = enabled and true or false
        if not overlay_autofade_enabled then
          stop_typing_timer()
          if #get_visible_overlays() > 0 then
            apply_fg_alpha_all()
          end
        end
        save_overlay_prefs()
        write_overlay_status()
        if notify then
          pcall(function()
            hl.notification.create({
              text = overlay_autofade_enabled
                and ("Overlay Auto-fade: ON (" .. overlay_fg_alpha .. "% -> " .. clamp_alpha_step(overlay_fg_alpha + overlay_typing_delta, 20, 95) .. "%)")
                or ("Overlay Auto-fade: OFF (" .. overlay_fg_alpha .. "% 固定)"),
              timeout = 1800,
            })
          end)
        end
      end

      local function toggle_overlay_autofade()
        set_overlay_autofade(not overlay_autofade_enabled, true)
      end

      local function toggle_active_translucent()
        local w = hl.get_active_window()
        if not w then
          return
        end
        if window_alpha(w) < 100 then
          set_window_alpha(w, 100)
        else
          set_window_alpha(w, translucent_default_alpha)
        end
      end

      local function adjust_translucent(delta)
        if #get_visible_overlays() > 0 then
          stop_typing_timer()
          overlay_fg_alpha = clamp_alpha_step(overlay_fg_alpha + delta, 20, 95)
          apply_fg_alpha_all()
          save_overlay_prefs()
          write_overlay_status()
          return
        end
        local active = hl.get_active_window()
        if not active then
          return
        end
        local cur = window_alpha(active)
        local next_pct = cur + delta
        if next_pct < 20 then
          next_pct = 20
        elseif next_pct >= 100 then
          next_pct = 100
        else
          next_pct = clamp_alpha_step(next_pct, 20, 95)
        end
        set_window_alpha(active, next_pct)
      end

      _G.hypr_overlay_ctl = function(action, value)
        if action == "toggle" then
          toggle_overlay()
        elseif action == "hide" then
          toggle_overlay_hide()
        elseif action == "autofade" then
          set_overlay_autofade(value == true, false)
        elseif action == "autofade_toggle" then
          toggle_overlay_autofade()
        elseif action == "fg_alpha" and type(value) == "number" then
          stop_typing_timer()
          overlay_fg_alpha = clamp_alpha_step(value, 20, 95)
          if #get_visible_overlays() > 0 then
            apply_fg_alpha_all()
          end
          save_overlay_prefs()
          write_overlay_status()
        elseif action == "adjust_alpha" and type(value) == "number" then
          stop_typing_timer()
          overlay_fg_alpha = clamp_alpha_step(overlay_fg_alpha + value, 20, 95)
          if #get_visible_overlays() > 0 then
            apply_fg_alpha_all()
          end
          save_overlay_prefs()
          write_overlay_status()
        elseif action == "typing_delta" and type(value) == "number" then
          overlay_typing_delta = clamp_alpha_step(value, 0, 50)
          if #get_visible_overlays() > 0 and is_typing and overlay_autofade_enabled then
            apply_fg_alpha_all()
          end
          save_overlay_prefs()
          write_overlay_status()
        elseif action == "typing_idle_ms" and type(value) == "number" then
          overlay_typing_idle_ms = math.max(300, math.min(10000, math.floor(value)))
          save_overlay_prefs()
          write_overlay_status()
        elseif action == "show_bar_icon" then
          overlay_show_bar_icon = value == true
          save_overlay_prefs()
          write_overlay_status()
        elseif action == "sync" then
          write_overlay_status()
        end
        return hl.dsp.no_op()
      end

      hl.on("workspace.active", function()
        local visible = get_visible_overlays()
        if #visible == 0 then
          return
        end
        local ws = hl.get_active_workspace()
        local target_ws = workspace_selector(ws)
        if not ws or not target_ws then
          return
        end
        local mon = hl.get_active_monitor()
        for _, ov in ipairs(visible) do
          if ov.pinned then
            hl.dispatch(hl.dsp.window.pin({ window = ov }))
          end
          if not ov.workspace or ov.workspace.name ~= ws.name then
            hl.dispatch(hl.dsp.window.move({ workspace = target_ws, follow = false, window = ov }))
          end
          fit_overlay_fullscreen(ov, mon)
        end
        demote_foreground_windows(ws.name)
        promote_workspace_windows(ws)
        write_overlay_status()
      end)

      hl.on("window.open", function(w)
        if #get_visible_overlays() == 0 or not w then
          return
        end
        if window_has_tag(w, overlay_tag) or w.pinned then
          return
        end
        local ws = hl.get_active_workspace()
        if ws and w.workspace and w.workspace.name == ws.name then
          promote_workspace_windows(ws)
        end
      end)

      hl.on("window.active", function()
        if #get_visible_overlays() > 0 then
          push_overlays_to_bottom()
        end
      end)

      hl.on("window.close", function()
        if #find_windows_with_tag(overlay_tag) == 0 then
          stop_typing_timer()
          demote_foreground_windows(nil)
        end
        write_overlay_status()
      end)

      hl.on("input.keyboard.key", function()
        if not overlay_autofade_enabled or #get_visible_overlays() == 0 then
          return
        end
        if not is_typing then
          is_typing = true
          apply_fg_alpha_all()
          write_overlay_status()
        end
        reset_typing_timer()
      end)

      write_overlay_status()

      hl.bind(mod .. " + O",              toggle_overlay)
      hl.bind(mod .. " + SHIFT + O",      toggle_overlay_hide)
      hl.bind(mod .. " + CTRL + O",       toggle_overlay_autofade)
      hl.bind(mod .. " + ALT + O",        toggle_active_translucent)
      hl.bind(mod .. " + ALT + up",       function() adjust_translucent(5) end,  { repeating = true })
      hl.bind(mod .. " + ALT + down",     function() adjust_translucent(-5) end, { repeating = true })
      hl.bind(mod .. " + ALT + mouse_up",   function() adjust_translucent(5) end)
      hl.bind(mod .. " + ALT + mouse_down", function() adjust_translucent(-5) end)

      -- Window groups (tabbed containers)
      hl.bind(mod .. " + G",           hl.dsp.group.toggle())
      hl.bind(mod .. " + ALT + Tab",   hl.dsp.group.next())
      hl.bind(mod .. " + SHIFT + Tab", hl.dsp.group.prev())
      hl.bind(mod .. " + ALT + G",     hl.dsp.group.lock())

      -- Special workspace (scratchpad)
      hl.bind(mod .. " + S",       hl.dsp.workspace.toggle_special("magic"))
      hl.bind(mod .. " + ALT + S", hl.dsp.window.move({ workspace = "special:magic" }))

      -- Screenshots & color picker
      hl.bind(mod .. " + SHIFT + S", hl.dsp.exec_cmd(${builtins.toJSON "${lib.getExe screenshotBin} region"}),     { dont_inhibit = true })
      hl.bind(mod .. " + Print",     hl.dsp.exec_cmd(${builtins.toJSON "${lib.getExe screenshotBin} window"}),     { dont_inhibit = true })
      hl.bind("Print",               hl.dsp.exec_cmd(${builtins.toJSON "${lib.getExe screenshotBin} region"}),     { dont_inhibit = true })
      hl.bind("SHIFT + Print",       hl.dsp.exec_cmd(${builtins.toJSON "${lib.getExe screenshotBin} region"}),     { dont_inhibit = true })
      hl.bind("CTRL + Print",        hl.dsp.exec_cmd(${builtins.toJSON "${lib.getExe screenshotBin} quick-full"}), { dont_inhibit = true })
      hl.bind(mod .. " + SHIFT + P", hl.dsp.exec_cmd(${builtins.toJSON "${hyprpickerBin} -a"}))

      -- Focus navigation (Super+L is reserved exclusively for hyprlock; use Super+Right for right focus)
      hl.bind(mod .. " + left",  hl.dsp.focus({ direction = "left" }))
      hl.bind(mod .. " + right", hl.dsp.focus({ direction = "right" }))
      hl.bind(mod .. " + up",    hl.dsp.focus({ direction = "up" }))
      hl.bind(mod .. " + down",  hl.dsp.focus({ direction = "down" }))
      hl.bind(mod .. " + H",     hl.dsp.focus({ direction = "left" }))
      hl.bind(mod .. " + J",     hl.dsp.focus({ direction = "down" }))
      hl.bind(mod .. " + K",     hl.dsp.focus({ direction = "up" }))

      -- Move windows
      hl.bind(mod .. " + SHIFT + left",  hl.dsp.window.move({ direction = "left" }))
      hl.bind(mod .. " + SHIFT + right", hl.dsp.window.move({ direction = "right" }))
      hl.bind(mod .. " + SHIFT + up",    hl.dsp.window.move({ direction = "up" }))
      hl.bind(mod .. " + SHIFT + down",  hl.dsp.window.move({ direction = "down" }))
      hl.bind(mod .. " + SHIFT + H",     hl.dsp.window.move({ direction = "left" }))
      hl.bind(mod .. " + SHIFT + J",     hl.dsp.window.move({ direction = "down" }))
      hl.bind(mod .. " + SHIFT + K",     hl.dsp.window.move({ direction = "up" }))
      hl.bind(mod .. " + SHIFT + L",     hl.dsp.window.move({ direction = "right" }))

      -- Workspaces 1..10 (key 0 maps to workspace 10)
      for i = 1, 10 do
        local key = tostring(i % 10)
        hl.bind(mod .. " + " .. key,           hl.dsp.focus({ workspace = i }))
        hl.bind(mod .. " + SHIFT + " .. key,   hl.dsp.window.move({ workspace = i }))
      end

      -- Mouse window drag/resize and workspace scroll (standard Hyprland UX)
      hl.bind(mod .. " + mouse_down", hl.dsp.focus({ workspace = "e+1" }))
      hl.bind(mod .. " + mouse_up",   hl.dsp.focus({ workspace = "e-1" }))
      hl.bind(mod .. " + mouse:272",  hl.dsp.window.drag(),   { mouse = true })
      hl.bind(mod .. " + mouse:273",  hl.dsp.window.resize(), { mouse = true })

      -- Volume & display brightness (repeat while held, active even on lock screen)
      hl.bind("XF86AudioRaiseVolume",  hl.dsp.exec_cmd(${builtins.toJSON "${volumeUp}"}), { locked = true, repeating = true })
      hl.bind("XF86AudioLowerVolume",  hl.dsp.exec_cmd(${builtins.toJSON "${pactl} set-sink-volume @DEFAULT_SINK@ -5%"}), { locked = true, repeating = true })
      hl.bind("XF86AudioMute",         hl.dsp.exec_cmd(${builtins.toJSON "${pactl} set-sink-mute @DEFAULT_SINK@ toggle"}), { locked = true })
      hl.bind("XF86AudioMicMute",      hl.dsp.exec_cmd(${builtins.toJSON "${pactl} set-source-mute @DEFAULT_SOURCE@ toggle"}), { locked = true })
      hl.bind("XF86MonBrightnessUp",   hl.dsp.exec_cmd(${builtins.toJSON "${brightnessctl} set +5%"}), { locked = true, repeating = true })
      hl.bind("XF86MonBrightnessDown", hl.dsp.exec_cmd(${builtins.toJSON "${brightnessctl} set 5%-"}), { locked = true, repeating = true })
      hl.bind(mod .. " + Escape",      hl.dsp.exec_cmd(${builtins.toJSON "${idleDpmsOffCmd}"}), { locked = true })

      -- Alt+Tab / Alt+Shift+Tab window switching is managed by hyprshell.service.

      -- Interactive resize submap
      hl.define_submap("resize", function()
        hl.bind("right",  hl.dsp.window.resize({ x = 24,  y = 0,   relative = true }), { repeating = true })
        hl.bind("left",   hl.dsp.window.resize({ x = -24, y = 0,   relative = true }), { repeating = true })
        hl.bind("up",     hl.dsp.window.resize({ x = 0,   y = -24, relative = true }), { repeating = true })
        hl.bind("down",   hl.dsp.window.resize({ x = 0,   y = 24,  relative = true }), { repeating = true })
        hl.bind("l",      hl.dsp.window.resize({ x = 24,  y = 0,   relative = true }), { repeating = true })
        hl.bind("h",      hl.dsp.window.resize({ x = -24, y = 0,   relative = true }), { repeating = true })
        hl.bind("k",      hl.dsp.window.resize({ x = 0,   y = -24, relative = true }), { repeating = true })
        hl.bind("j",      hl.dsp.window.resize({ x = 0,   y = 24,  relative = true }), { repeating = true })
        hl.bind("Return", hl.dsp.submap("reset"))
        hl.bind("Escape", hl.dsp.submap("reset"))
        hl.bind(mod .. " + R", hl.dsp.submap("reset"))
      end)

      -- Safety net: the resize submap swallows h/j/k/l and Super shortcuts,
      -- so notify on enter/exit and leave it automatically after 5s without input.
      local resize_timer = nil
      local function stop_resize_timer()
        if resize_timer then
          pcall(function() resize_timer:set_enabled(false) end)
          resize_timer = nil
        end
      end
      local function arm_resize_timer()
        stop_resize_timer()
        resize_timer = hl.timer(function()
          resize_timer = nil
          if hl.get_current_submap() == "resize" then
            hl.dispatch(hl.dsp.submap("reset"))
          end
        end, { timeout = 5000, type = "oneshot" })
      end
      hl.on("keybinds.submap", function(name)
        if name == "resize" then
          hl.exec_cmd(${builtins.toJSON "${pkgs.libnotify}/bin/notify-send -t 2500 -u low 'リサイズモード' 'Esc / Enter / Super+R で終了（5秒操作なしで自動終了）'"})
          arm_resize_timer()
        else
          stop_resize_timer()
        end
      end)
      hl.on("input.keyboard.key", function()
        if hl.get_current_submap() == "resize" then
          arm_resize_timer()
        end
      end)
    '';
  };

  # Because wayland.windowManager.hyprland.package = null, provide our own
  # onChange hook so live Hyprland sessions reload immediately on HM switch.
  xdg.configFile."hypr/hyprland.lua".onChange = ''
    runtimeDir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    if [ -d "$runtimeDir/hypr" ]; then
      for inst in $(${hyprctlBin} instances -j 2>/dev/null | ${pkgs.jq}/bin/jq -r '.[].instance' 2>/dev/null || true); do
        ${hyprctlBin} -i "$inst" reload config-only >/dev/null 2>&1 || true
        ${hyprctlBin} -i "$inst" setcursor ${lib.escapeShellArg theme.cursor.name} ${cursorSizeStr} >/dev/null 2>&1 || true
      done
    fi
  '';

  # Colorshell (GTK4 + Astal): top bar, notifications, control center, runner,
  # logout menu, OSD, wallpaper switcher + pywal16 dynamic color engine.
  # Disable Colorshell's bundled hyprlock template (uses removed disable_loading_bar
  # and bare bash/playerctl/hostnamectl missing from hypridle's service PATH);
  # configure programs.hyprlock explicitly below.
  programs.colorshell = {
    enable = true;
    package = colorshellPkg;
    hyprpaper.enable = true;
    hyprsunset.enable = true;
    hyprlock.enable = false;
    settings = {
      color = {
        engine = "pywal16";
        backend = "default";
      };
      wallpaper = {
        dirs = [ "~/wallpapers" ];
        positioning = "cover";
        splash = false;
      };
      aliases = {
        terminal = "ghostty";
        file_manager = "nemo";
        media = "mpv";
      };
      clock = {
        date_format = "%a %m-%d %H:%M:%S";
      };
      workspaces = {
        always_show_id = true;
      };
      notifications = {
        position_h = "right";
        position_v = "top";
        timeout_low = 4000;
        timeout_normal = 7000;
        timeout_critical = 0;
        hold_on_hover = true;
      };
      misc = {
        match_window_border_color = true;
      };
    };
  };

  # T3 Code (v0.1.11) orchestration RPC → $XDG_RUNTIME_DIR/agent-run-status.json.
  systemd.user.services.agent-run-status = {
    Unit = {
      Description = "T3 Code agent run status for Colorshell";
      After = [ "graphical-session.target" ];
      BindsTo = [ "graphical-session.target" ];
      ConditionEnvironment = "XDG_CURRENT_DESKTOP=Hyprland";
      StartLimitIntervalSec = 30;
      StartLimitBurst = 5;
    };
    Service = {
      ExecStart = "${agentRunBin} daemon";
      Restart = "on-failure";
      RestartSec = 2;
      Environment = [
        "T3CODE_HOME=${config.xdg.dataHome}/t3"
        "AGENT_RUN_T3=${t3Bin}"
        "AGENT_RUN_T3_DESKTOP=${t3DesktopBin}"
        "AGENT_RUN_XDG_OPEN=${xdgOpenBin}"
      ];
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };

  systemd.user.services.colorshell = {
    Unit = {
      After = [ "hyprpaper.service" ];
      ConditionEnvironment = lib.mkForce "XDG_CURRENT_DESKTOP=Hyprland";
      StartLimitIntervalSec = 30;
      StartLimitBurst = 5;
    };
    Service = {
      # GApplication can exit 0 after a transient boot-time D-Bus registration
      # race (`Failed to register: ... org.gtk.Actions`), which `on-failure`
      # ignores. `PartOf=graphical-session.target` still stops it cleanly on logout.
      Restart = lib.mkForce "always";
      RestartSec = 2;
      Environment = [
        "TZDIR=${pkgs.tzdata}/share/zoneinfo"
        "COLORSHELL_ADAPTER_DEV=${if isChromebook then "AC" else "ACAD"}"
        "COLORSHELL_FLAKE_UPDATE_CMD=${lib.getExe openFlakeUpdate}"
        "COLORSHELL_FLAKE_UPDATE_CHECK_CMD=${flakeUpdateCheck}"
        "COLORSHELL_MY_SETTINGS_CHECK_CMD=${mySettingsStatus}"
        "COLORSHELL_REBUILD_CMD=${lib.getExe openRebuild}"
        "COLORSHELL_NTP_SYNC_CMD=${lib.getExe ntpSync}"
        "COLORSHELL_CAPS_CMD=${capsomniaPkg}/bin/cpsm"
        "COLORSHELL_CAPS_SETTINGS_CMD=${capsomniaPkg}/bin/capsomnia-settings"
        "COLORSHELL_CAPS_MENU_CMD=${capsomniaPkg}/bin/capsomnia-menu"
        "COLORSHELL_HYPRCTL_CMD=${hyprctlBin}"
        "COLORSHELL_POWER_SAVE_CMD=${lib.getExe config.mitac.scripts.powerSave}"
        "COLORSHELL_JQUAKE_OPEN_CMD=${lib.getExe jquakeOpen}"
        "COLORSHELL_JQUAKE_TOGGLE_CMD=${lib.getExe jquakeToggle}"
        "COLORSHELL_JQUAKE_MENU_CMD=${lib.getExe jquakeMenu}"
        "COLORSHELL_SERVICES_MENU_CMD=${lib.getExe servicesMenu}"
        "COLORSHELL_STARTUP_SOUND_CMD=${lib.getExe config.mitac.scripts.startupSound}"
        "COLORSHELL_CHEATSHEET_CMD=${showCheatsheet}"
        "COLORSHELL_POVO_CMD=${lib.getExe config.mitac.povoOasis.package}"
        "COLORSHELL_HOTSPOT_CMD=${lib.getExe config.mitac.hotspot.package}"
        "COLORSHELL_CALENDAR_SYNC_CMD=${lib.getExe config.mitac.icloudCalendar.package}"
        "COLORSHELL_BTOP_CMD=${openBtop}"
        "COLORSHELL_NMTUI_CMD=${openNmtui}"
        "COLORSHELL_GHOSTTY_CMD=${ghosttyBin}"
        "COLORSHELL_NEMO_CMD=${nemoBin}"
        "COLORSHELL_TAILSCALE_CMD=${pkgs.tailscale}/bin/tailscale"
        "COLORSHELL_PAPLAY_CMD=${pkgs.pulseaudio}/bin/paplay"
        "COLORSHELL_SOUND_DIR=${pkgs.sound-theme-freedesktop}/share/sounds/freedesktop/stereo"
        "COLORSHELL_AGENT_RUN_CMD=${agentRunBin}"
        "AGENT_RUN_T3=${t3Bin}"
        "AGENT_RUN_T3_DESKTOP=${t3DesktopBin}"
        "AGENT_RUN_XDG_OPEN=${xdgOpenBin}"
      ]
      ++ lib.optionals (!isChromebook) [
        "COLORSHELL_BATTERY_DEV=BAT1"
      ]
      # 未設定の端末（chromebook）ではバーの X壁紙 ボタンを出さない。
      ++ lib.optionals config.mitac.xLikesWallpaper.enable [
        "COLORSHELL_X_LIKES_CMD=${lib.getExe config.mitac.xLikesWallpaper.package}"
      ];
    };
  };

  # Periodic flake / .deb update probe for the Colorshell top-bar Updates indicator & notifications.
  systemd.user.services.flake-update-check = {
    Unit = {
      Description = "Check MySettings flake / pinned .deb updates for Colorshell";
      ConditionPathExists = "${repoPath}/flake.nix";
    };
    Service = {
      Type = "oneshot";
      ExecStart = flakeUpdateCheck;
      TimeoutStartSec = "3min";
      Nice = 15;
      IOSchedulingClass = "idle";
    };
  };
  systemd.user.timers.flake-update-check = {
    Unit = {
      Description = "Periodic flake update check for Colorshell";
      ConditionPathExists = "${repoPath}/flake.nix";
    };
    Timer = {
      # Boot+3min often races Wi-Fi/WARP; fetches then fail spuriously.
      OnBootSec = "5min";
      OnUnitActiveSec = "6h";
      Persistent = true;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # Does the running system match the live MySettings checkout?
  # my-settings-status compares the narHash embedded at build time with the
  # current worktree (see flake.nix); the Colorshell side-bar pill reads its JSON.
  systemd.user.services.my-settings-status = {
    Unit = {
      Description = "Compare MySettings checkout with the running system";
      ConditionPathExists = "${repoPath}/flake.nix";
    };
    Service = {
      Type = "oneshot";
      ExecStart = mySettingsStatus;
      TimeoutStartSec = "2min";
      Nice = 15;
      IOSchedulingClass = "idle";
    };
  };
  systemd.user.timers.my-settings-status = {
    Unit = {
      Description = "Periodic MySettings applied-state check";
      ConditionPathExists = "${repoPath}/flake.nix";
    };
    Timer = {
      OnBootSec = "2min";
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # Seed default wallpaper plus any images committed under modules/home/desktop/wallpapers/ into
  # ~/wallpapers so Colorshell (Super+W / # picker) can switch across both repo
  # presets and local images placed directly in ~/wallpapers/.
  home.file = {
    "wallpapers/nocturne-slate.png".source = wallpaperPng;
  }
  // repoWallpaperFiles;

  # Colorshell persists wallpaper switches by writing ~/.config/hypr/hyprpaper.conf.
  # Keep the file writable (do not set services.hyprpaper.settings, which creates a
  # read-only store symlink) and seed it when absent or replacing an old store symlink.
  home.activation.initHyprpaperConf = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    conf="${config.xdg.configHome}/hypr/hyprpaper.conf"
    if [ ! -e "$conf" ] || { [ -L "$conf" ] && [[ "$(readlink -f "$conf" 2>/dev/null || true)" == /nix/store/* ]]; }; then
      run rm -f "$conf"
      run mkdir -p "$(dirname "$conf")"
      run install -m 0644 "${initialHyprpaperConf}" "$conf"
    fi
  '';

  # Hyprlock (Hyprlock 0.9+ schema; replaces Colorshell's broken bundled template).
  programs.hyprlock = {
    enable = true;
    settings = {
      general = {
        hide_cursor = true;
        ignore_empty_input = true;
        immediate_render = true;
        fail_timeout = 1000;
        text_trim = false;
        fractional_scaling = 2;
      };
      animations = {
        enabled = true;
        bezier = [
          "smoothOut, 0.22, 1.0, 0.36, 1.0"
          "quick, 0.15, 0, 0.1, 1"
        ];
        animation = [
          "fadeIn, 1, 1.5, smoothOut"
          "fadeOut, 1, 1.5, smoothOut"
          "inputFieldDots, 1, 1.6, quick"
        ];
      };
      auth = {
        pam.enabled = true;
        fingerprint.enabled = false;
      };
      background = [
        {
          monitor = "";
          path = "screenshot";
          blur_passes = 3;
          blur_size = 5;
          brightness = 0.65;
          contrast = 0.95;
          vibrancy = 0.15;
          color = "rgb(${p.bgHex})";
        }
      ];
      label = [
        {
          monitor = "";
          text = "cmd[update:15000] ${lockStatusCmd}";
          color = "rgb(${p.fgSecondaryHex})";
          font_size = 13;
          font_family = theme.font.mono;
          position = "28, -22";
          halign = "left";
          valign = "top";
          shadow_passes = 1;
          shadow_size = 2;
          shadow_color = "rgb(${p.bgHex})";
          shadow_boost = 0.35;
        }
        {
          monitor = "";
          text = "cmd[update:30000] ${lockBatteryCmd}";
          color = "rgb(${p.fgSecondaryHex})";
          font_size = 13;
          font_family = theme.font.mono;
          position = "-28, -22";
          halign = "right";
          valign = "top";
          shadow_passes = 1;
          shadow_size = 2;
          shadow_color = "rgb(${p.bgHex})";
          shadow_boost = 0.35;
        }
        {
          monitor = "";
          text = "$TIME";
          color = "rgb(${p.fgHex})";
          shadow_passes = 2;
          shadow_size = 4;
          shadow_color = "rgb(${p.bgHex})";
          shadow_boost = 0.45;
          font_size = 108;
          font_family = "Adwaita Sans";
          position = "0, -96";
          halign = "center";
          valign = "top";
        }
        {
          monitor = "";
          text = ''cmd[update:60000] ${pkgs.coreutils}/bin/date +"%Y年%-m月%-d日 (%a)"'';
          color = "rgb(${p.fgSecondaryHex})";
          shadow_passes = 1;
          shadow_size = 3;
          shadow_color = "rgb(${p.bgHex})";
          shadow_boost = 0.4;
          font_size = 20;
          font_family = "Adwaita Sans";
          position = "0, -248";
          halign = "center";
          valign = "top";
        }
        {
          monitor = "";
          text = "cmd[update:10000] ${lockMediaCmd}";
          color = "rgb(${p.fgSecondaryHex})";
          font_size = 13;
          font_family = "Adwaita Sans";
          position = "0, 56";
          halign = "center";
          valign = "bottom";
          shadow_passes = 1;
          shadow_size = 2;
          shadow_color = "rgb(${p.bgHex})";
          shadow_boost = 0.35;
        }
        {
          monitor = "";
          text = "Super+Esc で画面消灯";
          color = "rgb(${p.fgMutedHex})";
          font_size = 11;
          font_family = theme.font.mono;
          position = "0, 18";
          halign = "center";
          valign = "bottom";
        }
      ];
      input-field = [
        {
          monitor = "";
          size = "320, 48";
          outline_thickness = 2;
          rounding = -1;
          dots_size = 0.24;
          dots_spacing = 0.36;
          dots_center = true;
          outer_color = "rgba(${p.accentHex}99) rgba(${p.accentAltHex}99) 45deg";
          inner_color = "rgba(${p.surfaceHex}cc)";
          font_color = "rgb(${p.fgHex})";
          fade_on_empty = false;
          placeholder_text = ''<span foreground="##${p.fgMutedHex}">パスワードを入力…</span>'';
          hide_input = false;
          check_color = "rgba(${p.accentHex}ee) rgba(${p.accentAltHex}ee) 120deg";
          fail_color = "rgb(${p.dangerHex})";
          fail_text = "<i>認証失敗 ($ATTEMPTS)</i>";
          capslock_color = "rgb(${p.warningHex})";
          bothlock_color = "rgb(${p.warningHex})";
          position = "0, -40";
          halign = "center";
          valign = "center";
          shadow_passes = 2;
          shadow_size = 6;
          shadow_color = "rgb(${p.bgHex})";
          shadow_boost = 0.35;
        }
      ];
    };
  };

  # Keep Hyprpaper and Hypridle scoped to Hyprland so COSMIC uses cosmic-bg / cosmic-idle.
  systemd.user.services.hyprpaper.Unit.ConditionEnvironment =
    lib.mkForce "XDG_CURRENT_DESKTOP=Hyprland";
  systemd.user.services.hypridle.Unit.ConditionEnvironment =
    lib.mkForce "XDG_CURRENT_DESKTOP=Hyprland";

  # Hypridle: 45s DPMS off while locked, 5m dim -> 10m lock (5s grace) -> 15m DPMS off.
  services.hypridle = {
    enable = true;
    settings = {
      general = {
        lock_cmd = "${lockOnceCmd}";
        before_sleep_cmd = "${pkgs.systemd}/bin/loginctl lock-session";
        after_sleep_cmd = "${idleDpmsOnCmd}";
        inhibit_sleep = 3;
        ignore_dbus_inhibit = false;
      };
      listener = [
        {
          timeout = 45;
          on-timeout = "${idleLockDpmsOffCmd}";
          on-resume = "${idleDpmsOnCmd}";
        }
        {
          timeout = 300;
          on-timeout = "${idleDimCmd}";
          on-resume = "${idleUndimCmd}";
        }
        {
          timeout = 600;
          on-timeout = "${idleLockCmd}";
        }
        {
          timeout = 900;
          on-timeout = "${idleDpmsOffCmd}";
          on-resume = "${idleDpmsOnCmd}";
        }
      ];
    };
  };

  xdg.configFile."satty/config.toml".text = ''
    [general]
    early-exit = ["copy", "save"]
    corner-roundness = ${toString theme.radius.window}
    initial-tool = "arrow"
    copy-command = "wl-copy"
    output-filename = "~/Pictures/Screenshots/screenshot-%Y%m%d-%H%M%S.png"
    actions-on-enter = ["save-to-clipboard", "exit"]
    actions-on-escape = ["exit"]
    annotation-size-factor = 1.0

    [font]
    family = "sans-serif"

    [color-palette]
    palette = [
      "${p.accent}",
      "${p.danger}",
      "${p.warning}",
      "${p.success}",
      "${p.accentAlt}",
      "#ffffff",
    ]
  '';
}
