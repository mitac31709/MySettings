# Headless OpenCode runner & on-demand Colab Inkling proxy for `gmktek`.
# Provides `opencode`, the `opencode-job` wrapper for systemd timers / subagents,
# shared provider config in /etc/opencode/opencode.json, and the user-level
# colab-inkling-proxy service.
{
  lib,
  pkgs,
  ...
}:

let
  opencodeProviders = import ../../lib/opencode-providers.nix;

  opencodeConfig = {
    provider = {
      "colab-inkling" = opencodeProviders."colab-inkling";
      fireworks = {
        npm = "@ai-sdk/openai-compatible";
        name = "Fireworks AI";
        options = {
          baseURL = "https://api.fireworks.ai/inference/v1";
          apiKey = "{env:FIREWORKS_API_KEY}";
        };
        models = {
          "deepseek-v4p1-flash-1214" = {
            name = "DeepSeek V4.1 Flash 1214 (Fireworks)";
            tool_call = true;
            reasoning = true;
          };
        };
      };
      openrouter = {
        npm = "@ai-sdk/openai-compatible";
        name = "OpenRouter";
        options = {
          baseURL = "https://openrouter.ai/api/v1";
          apiKey = "{env:OPENROUTER_API_KEY}";
        };
        models = {
          "meta/muse-ember-1.1" = {
            name = "Muse Ember 1.1 (OpenRouter)";
            tool_call = true;
            reasoning = true;
          };
        };
      };
    };
  };

  opencodeJob = pkgs.writeShellApplication {
    name = "opencode-job";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.opencode
    ];
    text = ''
      model="colab-inkling/inkling-2-mini"
      job_timeout="300s"

      while (($# > 0)); do
        case "$1" in
          --model)
            model="$2"
            shift 2
            ;;
          --timeout)
            job_timeout="$2"
            shift 2
            ;;
          --)
            shift
            break
            ;;
          -h|--help)
            echo "Usage: opencode-job [--model PROVIDER/MODEL] [--timeout DURATION] [--] PROMPT..."
            exit 0
            ;;
          *)
            break
            ;;
        esac
      done

      if (($# == 0)); then
        echo "opencode-job: prompt is required" >&2
        exit 1
      fi

      if [[ -r "$HOME/.openclaw/.env" ]]; then
        set -a
        # shellcheck disable=SC1091
        source "$HOME/.openclaw/.env"
        set +a
      fi

      exec timeout "$job_timeout" opencode run --model "$model" "$@"
    '';
  };
in
{
  environment.systemPackages = [
    pkgs.opencode
    opencodeJob
  ];

  environment.etc."opencode/opencode.json".text = builtins.toJSON opencodeConfig;

  environment.variables.OPENCODE_CONFIG = "/etc/opencode/opencode.json";

  systemd.user.services.colab-inkling-proxy = {
    description = "On-demand Google Colab Inkling OpenAI-compatible proxy (colab-inkling)";
    after = [ "network-online.target" ];
    wantedBy = [ "default.target" ];
    unitConfig = {
      ConditionPathExists = "/home/mitac/MySettings/pkgs/colab-inkling/colab_inkling.py";
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };
    environment = {
      PATH = lib.mkForce "/home/mitac/.local/bin:/etc/profiles/per-user/mitac/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin";
      COLAB_INKLING_HOST = "0.0.0.0";
      COLAB_INKLING_PORT = "18924";
      COLAB_INKLING_GPU = "L4";
      COLAB_INKLING_MODEL = "inkling-2-mini";
      COLAB_INKLING_PARALLEL = "3";
      COLAB_INKLING_CONTEXT_LENGTH = "32768";
      COLAB_INKLING_REASONING_BUDGET = "0";
      COLAB_INKLING_ENABLE_DRAFT = "0";
      COLAB_INKLING_ENABLE_VISION = "0";
      COLAB_INKLING_IDLE_TIMEOUT = "900";
      COLAB_INKLING_DISCONNECT_TIMEOUT = "180";
    };
    serviceConfig = {
      Type = "simple";
      EnvironmentFile = "-%h/.config/colab-inkling/env";
      ExecStart = "${pkgs.python3}/bin/python3 /home/mitac/MySettings/pkgs/colab-inkling/colab_inkling.py serve";
      TimeoutStopSec = 30;
      Restart = "on-failure";
      RestartSec = 5;
    };
  };
}
