# RQuickShare writes ~/.config/autostart/RQuickShare.desktop with a hardcoded
# /nix/store/... path that breaks after upgrades/GC. Rewrite Exec= to the
# stable per-user profile symlink (same approach as vivaldi-pwa-desktop.nix).
#
# Also keep startminimized=true so login autostart lands in the tray without
# popping the main window (RQuickShare rewrites .settings.json itself).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  rquickshareBin = "${config.home.profileDirectory}/bin/rquickshare";

  fixDesktopScript = pkgs.writeShellApplication {
    name = "rquickshare-desktop-fix";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      set -euo pipefail
      autostart="''${XDG_CONFIG_HOME:-$HOME/.config}/autostart"
      desktop="$autostart/RQuickShare.desktop"
      target='${rquickshareBin}'
      if [[ ! -e "$target" || -L "$desktop" || ! -f "$desktop" ]]; then
        exit 0
      fi
      if ! grep -qE '^Exec=/nix/store/[^ ]*rquickshare' "$desktop"; then
        exit 0
      fi
      tmp="$(mktemp)"
      while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
          Exec=/nix/store/*rquickshare*)
            args="''${line#Exec=}"
            args="''${args%"''${args##*[![:space:]]}"}"
            rest="''${args#* }"
            if [[ "$args" == "$rest" ]]; then
              printf 'Exec=%s\n' "$target"
            else
              printf 'Exec=%s %s\n' "$target" "$rest"
            fi
            ;;
          *)
            printf '%s\n' "$line"
            ;;
        esac
      done <"$desktop" >"$tmp"
      if ! cmp -s "$desktop" "$tmp"; then
        mv "$tmp" "$desktop"
        echo "Fixed RQuickShare autostart desktop: $desktop"
      else
        rm -f "$tmp"
      fi
    '';
  };

  ensureMinimizedScript = pkgs.writeShellApplication {
    name = "rquickshare-ensure-minimized";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      set -euo pipefail
      cfg="''${XDG_DATA_HOME:-$HOME/.local/share}/dev.mandre.rquickshare/.settings.json"
      dir="$(dirname "$cfg")"
      mkdir -p "$dir"

      data='{}'
      mode='644'
      if [[ -f "$cfg" && ! -L "$cfg" ]]; then
        mode="$(stat -c '%a' "$cfg")"
        if loaded="$(jq -c 'if type == "object" then . else empty end' "$cfg" 2>/dev/null)" && [[ -n "$loaded" ]]; then
          data="$loaded"
        fi
      fi

      if jq -e '.startminimized == true' <<<"$data" >/dev/null; then
        exit 0
      fi

      tmp="$(mktemp "$dir/.settings.json.XXXXXX")"
      if ! jq --indent 2 '
        .startminimized = true
        | (if has("autostart") then . else .autostart = true end)
        | (if has("realclose") then . else .realclose = false end)
        | (if has("visibility") then . else .visibility = 0 end)
      ' <<<"$data" >"$tmp"; then
        rm -f "$tmp"
        exit 1
      fi
      chmod "$mode" "$tmp"
      mv "$tmp" "$cfg"
      printf 'Set RQuickShare startminimized=true: %s\n' "$cfg"
    '';
  };
in
{
  home.activation.fixRQuickShareDesktop = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${fixDesktopScript}/bin/rquickshare-desktop-fix || true
  '';

  home.activation.ensureRQuickShareMinimized = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${ensureMinimizedScript}/bin/rquickshare-ensure-minimized || true
  '';

  systemd.user.services.rquickshare-desktop-fix = {
    Unit = {
      Description = "Rewrite RQuickShare autostart .desktop Exec path to current profile";
      After = [ "graphical-session.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${fixDesktopScript}/bin/rquickshare-desktop-fix";
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };

  systemd.user.services.rquickshare-ensure-minimized = {
    Unit = {
      Description = "Ensure RQuickShare starts minimized to tray";
      After = [ "graphical-session.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${ensureMinimizedScript}/bin/rquickshare-ensure-minimized";
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };
}
