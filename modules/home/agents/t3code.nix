# T3 Code helper scripts and declarative settings.json overrides.
# T3 Code itself (`~/.local/bin/t3` and `t3code.service`) is self-managed via
# `t3 install` / `t3 service install` / `t3 update` so desktop hosts stay on
# the same version as GMKTek without Nix package pinning.
# Keeps $T3CODE_HOME/userdata/settings.json writable so in-app Settings changes work
# without EROFS, while reproducing declared provider binary paths.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  openWebScript = pkgs.writeShellApplication {
    name = "t3code-open-web";
    text = ''
      url="http://127.0.0.1:3773"
      case "''${1:-}" in
        t3code://app/*)
          url="http://127.0.0.1:3773/''${1#t3code://app/}"
          ;;
        http://* | https://*)
          url="$1"
          ;;
      esac
      exec ${pkgs.vivaldi}/bin/vivaldi --profile-directory=Default --app="$url"
    '';
  };

  syncScript = pkgs.writeShellApplication {
    name = "t3code-sync-declared-config";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      t3_home="''${T3CODE_HOME:-${config.xdg.dataHome}/t3}"
      if [[ ! -d "$t3_home" && -d "$HOME/.t3" ]]; then
        t3_home="$HOME/.t3"
      fi
      settings_file="$t3_home/userdata/settings.json"
      if [[ -L "$settings_file" ]]; then
        exit 0
      fi

      existing='{}'
      file_exists=0
      if [[ -f "$settings_file" ]]; then
        file_exists=1
        if [[ -s "$settings_file" ]]; then
          existing="$(jq -c '.' "$settings_file")"
        fi
      fi

      # Usage-limit stops should auto-continue when the provider reports a reset time,
      # and point T3 Code at the native `antigravity` CLI (v1.5+) instead of the
      # downloaded 1.4.5 `agy_acp_server.par` bundle, which omits Orchestrator models.
      merged="$(
        jq -c '
          .autoResumeLimitedThreads = true
          | .providerInstances = (.providerInstances // {})
          | .providerInstances.antigravity = (
              (.providerInstances.antigravity // {})
              | .driver = "antigravity"
              | (if has("enabled") then . else .enabled = true end)
              | (if has("usageAccess") then . else .usageAccess = "allowed" end)
              | .config = ((.config // {}) | .binaryPath = "antigravity")
            )
        ' <<<"$existing"
      )"

      if ((file_exists == 1)) && jq -ne --argjson a "$existing" --argjson b "$merged" '$a == $b' >/dev/null; then
        exit 0
      fi

      dir="$(dirname "$settings_file")"
      mkdir -p "$dir"
      tmp="$(mktemp "$dir/.settings.json.XXXXXX")"
      if ! jq --indent 2 '.' <<<"$merged" >"$tmp"; then
        rm -f "$tmp"
        exit 1
      fi
      chmod 0600 "$tmp"
      mv "$tmp" "$settings_file"
    '';
  };
in
{
  home.packages = [
    openWebScript
  ];

  # Desktop entry for Super+D (rofi drun) and t3code:// links so they open
  # the running self-managed T3 Code server's Web UI.
  xdg.desktopEntries.t3code = {
    name = "T3 Code";
    comment = "Minimal web GUI for coding agents (http://127.0.0.1:3773)";
    exec = "${openWebScript}/bin/t3code-open-web %U";
    icon = "t3code";
    terminal = false;
    categories = [ "Development" ];
    mimeType = [ "x-scheme-handler/t3code" ];
  };

  home.activation.syncT3CodeConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${syncScript}/bin/t3code-sync-declared-config || true
  '';
}
