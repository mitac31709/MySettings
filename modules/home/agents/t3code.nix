# T3 Code package, declarative settings.json overrides, and boot-time user service.
# Keeps $T3CODE_HOME/userdata/settings.json writable so in-app Settings changes work
# without EROFS, while reproducing declared provider binary paths.
# Because users.users.mitac.linger = true (modules/nixos/core/default.nix), the
# `t3code.service` user unit under default.target starts at system boot before
# graphical login and exposes the Web UI on 0.0.0.0:3773 (LAN + Tailscale).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  # T3 Code: desktop + `t3` CLI; PATH wraps already-installed agents (including raw `antigravity` CLI).
  # The Colorshell agent card (pkgs/agent-run-status) speaks this package's
  # RPC. modules/home/desktop/hyprland.nix rejects any version other than 0.1.11.
  t3codePkg = pkgs.symlinkJoin {
    name = "t3code-${pkgs.t3code.version}";
    paths = [
      (pkgs.t3code.override {
        enableClaude = true;
        enableCursor = true;
        enableCursorCli = true;
        enableOpencode = true;
      })
    ];
    nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
    postBuild = ''
      for program in "$out/bin"/*; do
        if [ -e "$program" ]; then
          wrapProgram "$program" --prefix PATH : ${lib.makeBinPath [ pkgs.antigravity ]}
        fi
      done
    '';
    inherit (pkgs.t3code) meta;
  };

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
    t3codePkg
    openWebScript
  ];

  # Override t3codePkg's t3code.desktop (which launches t3code-desktop and would
  # collide with t3code.service's server-owner.sqlite lock) so Super+D (rofi drun)
  # and t3code:// links open the running server's Web UI instead.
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

  # Background T3 Code server started at boot (linger + default.target) for
  # immediate LAN / Tailscale remote access and local browser use (http://127.0.0.1:3773).
  # Note: T3 Code locks $T3CODE_HOME/userdata/server-owner.sqlite exclusively, so
  # `t3code-desktop` cannot share the same T3CODE_HOME while this service runs.
  systemd.user.services.t3code = {
    Unit = {
      Description = "T3 Code server (LAN / Tailscale remote access)";
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };
    Service = {
      Type = "simple";
      WorkingDirectory = "%h";
      Environment = [
        "T3CODE_HOME=${config.xdg.dataHome}/t3"
        "T3CODE_LAN=true"
        # Put per-user Nix profile before npm-global/bin so Home Manager wrappers
        # (e.g. dsh pinned to official Node 22) are not shadowed by raw npm shims.
        "PATH=${config.home.homeDirectory}/.local/bin:/etc/profiles/per-user/${config.home.username}/bin:${config.home.homeDirectory}/.local/share/npm-global/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/run/wrappers/bin"
      ];
      ExecStart = "${t3codePkg}/bin/t3 serve --lan --port 3773";
      KillMode = "mixed";
      OOMPolicy = "continue";
      Restart = "always";
      RestartSec = 5;
      CPUWeight = 1000;
      IOWeight = 1000;
      MemoryLow = "1536M";
      OOMScoreAdjust = 100;
      ManagedOOMPreference = "avoid";
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };
}
