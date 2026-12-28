# On-demand Google Colab Inkling 2 Mini OpenAI-compatible proxy (`colab-inkling`).
# Exposes http://127.0.0.1:18924/v1 for OpenCode / T3 Code subagents.
# Wakes a Colab GPU (default L4) via google-colab-cli on first inference request
# and auto-stops after idle timeout (default 900s) so compute units aren't wasted.
# Optional overrides can be placed in ~/.config/colab-inkling/env.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  colabInkling = pkgs.writeShellApplication {
    name = "colab-inkling";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.openssh
      pkgs.uv
    ];
    text = ''
      export PATH="$HOME/.local/bin:$PATH"
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      exec ${lib.getExe pkgs.colab-inkling} "$@"
    '';
  };

  colabUrl = pkgs.writeShellApplication {
    name = "colab-url";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.xdg-utils
    ];
    text = ''
            cfg="$HOME/.config/opencode/opencode.json"
            default_url="http://127.0.0.1:18924/v1"

            if [[ ! -f "$cfg" ]]; then
              echo "colab-url: $cfg not found" >&2
              exit 1
            fi

            current_url() {
              jq -r '.provider["colab-inkling"].options.baseURL // empty' "$cfg"
            }

            sync_ctx() {
              local url="$1"
              local base="''${url%/v1}"
              local n_ctx
              n_ctx="$(curl -fsS --max-time 5 "''${base}/props" 2>/dev/null | jq -r '.default_generation_settings.n_ctx // empty' 2>/dev/null || true)"
              if [[ "$n_ctx" =~ ^[0-9]+$ ]] && (( n_ctx >= 4096 )); then
                local tmp
                tmp="$(mktemp "''${cfg}.XXXXXX")"
                jq --argjson ctx "$n_ctx" '.provider["colab-inkling"].models["qwen4-35b-a3b"].limit.context = $ctx' "$cfg" > "$tmp"
                mv "$tmp" "$cfg"
                echo "context: $n_ctx (synced from /props)"
              fi
            }

            set_url() {
              local url="$1"
              url="''${url%/}"
              if [[ "$url" != */v1 ]]; then
                url="''${url}/v1"
              fi
              local tmp
              tmp="$(mktemp "''${cfg}.XXXXXX")"
              jq --arg u "$url" '.provider["colab-inkling"].options.baseURL = $u' "$cfg" > "$tmp"
              mv "$tmp" "$cfg"
              echo "colab-inkling baseURL -> $url"
              if curl -fsS --max-time 5 "''${url}/models" >/dev/null 2>&1; then
                echo "health: OK (models reachable)"
                sync_ctx "$url"
              else
                echo "health: unreachable right now (normal if on-demand proxy is idle)"
              fi
            }

            case "''${1:-status}" in
              -h|--help)
                cat <<'USAGE'
      Usage:
        colab-url                 Show current colab-inkling baseURL, health, and sync context limit
        colab-url <URL>           Point OpenCode/T3 colab-inkling to a Web Colab URL (auto-appends /v1 & syncs context)
        colab-url reset           Restore default local proxy (http://127.0.0.1:18924/v1)
        colab-url web             Open the llama-server WebUI in the default browser
      USAGE
                ;;
              status)
                cur="$(current_url)"
                echo "baseURL: ''${cur:-<unset>}"
                if [[ -n "$cur" ]] && curl -fsS --max-time 5 "''${cur}/models" >/dev/null 2>&1; then
                  echo "health: OK"
                  sync_ctx "$cur"
                else
                  echo "health: unreachable (or proxy idle)"
                fi
                ;;
              reset)
                set_url "$default_url"
                ;;
              web)
                cur="$(current_url)"
                if [[ -z "$cur" ]]; then
                  echo "colab-url: baseURL is unset" >&2
                  exit 1
                fi
                exec xdg-open "''${cur%/v1}/"
                ;;
              http://*|https://*)
                set_url "$1"
                ;;
              *)
                echo "colab-url: unknown argument '$1' (try 'colab-url --help')" >&2
                exit 1
                ;;
            esac
    '';
  };
in
{
  home.packages = [
    colabInkling
    colabUrl
  ];

  systemd.user.services.colab-inkling-proxy = {
    Unit = {
      Description = "On-demand Google Colab Inkling 2 Mini OpenAI-compatible proxy";
      After = [ "network-online.target" ];
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };
    Service = {
      Type = "simple";
      Environment = [
        "PATH=${config.home.homeDirectory}/.local/bin:/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin"
        "COLAB_INKLING_HOST=127.0.0.1"
        "COLAB_INKLING_PORT=18924"
        "COLAB_INKLING_GPU=L4"
        "COLAB_INKLING_MODEL=inkling-2-mini"
        "COLAB_INKLING_IDLE_TIMEOUT=900"
        "COLAB_INKLING_DISCONNECT_TIMEOUT=180"
      ];
      EnvironmentFile = "-%h/.config/colab-inkling/env";
      ExecStart = "${lib.getExe colabInkling} serve";
      TimeoutStopSec = 30;
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };
}
