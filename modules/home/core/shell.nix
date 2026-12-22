# Bash aliases and helpers shared across all greetd sessions.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  # One option (default lib/machine.nix + flakeTarget). Works from any cwd,
  # not only inside the checkout. The flake-update* commands are store paths.
  repoPath = config.mitac.repoPath;
  defaultHost = config.mitac.flakeHost;
  inherit (import ../../../lib/machine.nix) hiraginoDir lolifoxArchive;
in
{
  programs.bash = {
    enable = true;
    historyFile = "${config.xdg.stateHome}/bash/history";
    # -1 = unlimited (bash: non-negative caps; negative / unset = no limit).
    historySize = -1;
    historyFileSize = -1;
    shellAliases = {
      ll = "ls -la";
      bcat = "bat";
      generations = "nixos-rebuild list-generations";
      # .deb URLs + nix flake update of every input.
      flake-update = lib.getExe config.mitac.scripts.flakeUpdate;
      # Waybar upd indicator: compare pinned debs + GitHub flake tips (no mutate).
      flake-update-check = lib.getExe config.mitac.scripts.flakeUpdateCheck;
      # Emergency: mute speakers/sink and restart audio stack (PulseAudio on Chromebook, PipeWire on VAIO).
      audio-panic = "if command -v chromebook-speaker-levels >/dev/null 2>&1; then chromebook-speaker-levels mute || true; else ${pkgs.pulseaudio}/bin/pactl set-sink-mute @DEFAULT_SINK@ 1 2>/dev/null || true; fi; for u in pulseaudio.service pipewire.service pipewire-pulse.service wireplumber.service; do systemctl --user restart $u 2>/dev/null || true; done";
      # When no display is up, gui wraps with cage; otherwise passthrough.
      vivaldi = "gui vivaldi";
      helium = "gui helium";
      lolifox = "gui lolifox";
      cursor = "gui cursor";
      code-cursor = "gui cursor";
      # Official Cursor Agent CLI name (`cursor-cli` ships cursor-agent only).
      agent = "cursor-agent";
      chatgpt = "gui chatgpt";
      grok-bot = "gui grok-bot";
      orca-ide = "gui orca-ide";
      onlyoffice-desktopeditors = "gui onlyoffice-desktopeditors";
      jquake = "gui JQuake";
      parsec = "gui parsecd";
      lutris = "gui lutris";
      trayscale = "gui trayscale";
      teams = "gui teams";
      rusty-teams = "gui teams";
    };
    # Top ~10 lines: command output; bottom: btop. Usage: runbtop <cmd> [args...]
    # rebuild: sudo on this TTY first; then nh os switch (build tree + ETA).
    initExtra = ''
      runbtop() {
        if [ "$#" -eq 0 ]; then
          printf 'usage: runbtop <command> [args...]\n' >&2
          return 1
        fi
        tmux new-session \; \
          send-keys -- "$(printf '%q ' "$@")" C-m \; \
          split-window -v -- btop \; \
          select-pane -t '{top}' \; \
          resize-pane -y 10 \; \
          select-pane -t '{bottom}'
      }

      rebuild() {
        local defaultTarget=${lib.escapeShellArg defaultHost}
        local target=""
        local useRemote=0
        local arg
        for arg in "$@"; do
          case "$arg" in
            -r|--remote)
              useRemote=1
              ;;
            -h|--help)
              printf 'usage: rebuild [--remote|-r] [host]\n'
              return 0
              ;;
            -*)
              printf 'rebuild: unknown option: %s\nusage: rebuild [--remote|-r] [host]\n' "$arg" >&2
              return 2
              ;;
            *)
              if [ -n "$target" ]; then
                printf 'rebuild: unexpected argument: %s\nusage: rebuild [--remote|-r] [host]\n' "$arg" >&2
                return 2
              fi
              target="$arg"
              ;;
          esac
        done
        target="''${target:-$defaultTarget}"
        local flakePath=${lib.escapeShellArg repoPath}
        # Ask for the password on the real TTY so nh's later sudo is cached.
        sudo -v || return $?
        # Resolve nh at call time (PATH) so GC of an old store path cannot break
        # a long-lived shell that still has this function body.
        local nh
        nh="$(command -v nh)" || {
          printf 'rebuild: nh not on PATH\n' >&2
          return 127
        }
        # pathExists of local-only assets (Hiragino OTFs, Patreon Lolifox
        # archive) is false in pure eval. Pass --impure only when present on
        # disk (nh 4.5 forwards args after -- to nix).
        local -a nhArgs=(os switch "$flakePath" -H "$target")
        local -a nixArgs=()
        if [ -d ${lib.escapeShellArg hiraginoDir} ] || [ -f ${lib.escapeShellArg lolifoxArchive} ]; then
          nixArgs+=(--impure)
        fi
        if [ "$useRemote" -eq 1 ]; then
          if [ ! -r /etc/nix/machines ]; then
            printf 'rebuild: /etc/nix/machines not found; cannot enable remote builder\n' >&2
            return 1
          fi
          nixArgs+=(--builders '@/etc/nix/machines')
        fi
        if [ "''${#nixArgs[@]}" -gt 0 ]; then
          nhArgs+=(-- "''${nixArgs[@]}")
        fi
        "$nh" "''${nhArgs[@]}"
        local rc=$?
        # 終了後に SGR と端末のパレット・動的色上書きを既定へ戻す (OSC 104 = palette,
        # OSC 110/111/112 = fg/bg/cursor)。根本原因 (colorshell の pywal16 が /dev/pts/* へ
        # OSC 4/10/11 を流し込む問題) は pkgs/colorshell/default.nix の `wal -s` で抑止済み。
        if [ -t 1 ]; then
          printf '\033[0m\033]104\033\\\033]110\033\\\033]111\033\\\033]112\033\\'
        fi
        return "$rc"
      }

      # Low-priority nix eval (CPU + IO). Prefer narrow config.… paths over options.…
      nix-eval-low() {
        nice -n 19 ionice -c3 nix eval "$@"
      }

      # Accept home LAN routes via Tailscale only when away. On the same
      # 192.168.1.0/24, --accept-routes steers LAN through galleria and breaks Wi-Fi.
      ts-home-routes() {
        case "''${1:-}" in
          on)
            tailscale set --accept-routes=true || return $?
            printf 'accept-routes=on（外出先向け。帰宅後は ts-home-routes off）\n'
            ;;
          off)
            tailscale set --accept-routes=false || return $?
            printf 'accept-routes=off（自宅 LAN 直通）\n'
            ;;
          status|"")
            if tailscale debug prefs 2>/dev/null | grep -q '"RouteAll": true'; then
              printf 'accept-routes=on\n'
            else
              printf 'accept-routes=off\n'
            fi
            ;;
          *)
            printf 'usage: ts-home-routes on|off|status\n' >&2
            return 2
            ;;
        esac
      }

      # Launch Parsec after clearing WARP and checking Tailscale to the host.
      # Host (Windows) must set app_custom_address to its Tailscale IP — see README.
      parsec-ts() {
        local host="''${1:-galleria-mitac}"
        warp-cli --accept-tos disconnect >/dev/null 2>&1 || warp-cli disconnect >/dev/null 2>&1 || true
        printf 'Tailscale ping %s …\n' "$host"
        if ! tailscale ping -c 2 -timeout 5s "$host"; then
          printf '到達できません。ホストの電源・Tailscale・WOL を確認してください。\n' >&2
          return 1
        fi
        gui parsecd
      }
    '';
  };

  # Structured SQLite shell history (Ctrl+R search + `atuin stats`).
  # Data stays under XDG via ATUIN_DATA_DIR in modules/home/core/programs.nix.
  programs.atuin = {
    enable = true;
    enableBashIntegration = true;
    # Keep Up Arrow on plain bash history and avoid hijacking `?` for Atuin AI.
    flags = [
      "--disable-up-arrow"
      "--disable-ai"
    ];
    # Local-only by default (no external sync/update traffic); redact common secrets.
    settings = {
      auto_sync = false;
      update_check = false;
      secrets_filter = true;
    };
  };
}
