# Declarative OpenClaw gateway and multi-agent configuration for host `gmktek`.
#
# Manages:
#   - /etc/openclaw/openclaw.json (read-only Nix config, OPENCLAW_NIX_MODE=1)
#   - openclaw-gateway.service (port 18789, loopback)
#   - openclaw-skill-review.{service,timer} (weekly Sunday 11:00 JST review of
#     workspace-main memory logs for Pattern A skill proposals)
#
# Secrets (GEMINI_API_KEY / GOOGLE_API_KEY, OPENROUTER_API_KEY,
# FIREWORKS_API_KEY, NVIDIA_API_KEY, DISCORD_BOT_TOKEN) are read at runtime
# from /home/mitac/.openclaw/.env via EnvironmentFile and SecretRef env lookups.
# Mutable state and workspaces live under /home/mitac/.openclaw.
{
  lib,
  pkgs,
  ...
}:
let
  user = "mitac";
  group = "users";
  homeDir = "/home/${user}";
  stateDir = "${homeDir}/.openclaw";
  envFile = "${stateDir}/.env";
  configPath = "/etc/openclaw/openclaw.json";
  gatewayPort = 18789;

  discordGuildId = "1575880937701507153";
  ownerDiscordUserId = "751341509068193840";

  frontModel = {
    primary = "google/gemini-4-helium";
    fallbacks = [
      "openrouter/meta/muse-ember-1.1"
      "fireworks/deepseek-v4p1-flash-1214"
    ];
  };

  subagentModel = {
    primary = "fireworks/deepseek-v4p1-flash-1214";
    fallbacks = [
      "openrouter/meta/muse-ember-1.1"
    ];
  };

  openclawConfig = {
    models = {
      mode = "merge";
      providers = {
        fireworks = {
          baseUrl = "https://api.fireworks.ai/inference/v1";
          apiKey = {
            source = "env";
            provider = "default";
            id = "FIREWORKS_API_KEY";
          };
          api = "openai-completions";
          models = [
            {
              id = "deepseek-v4p1-flash-1214";
              name = "DeepSeek V4.1 Flash 1214 (Fireworks)";
              reasoning = true;
            }
          ];
        };
        nvidia = {
          baseUrl = "https://integrate.api.nvidia.com/v1";
          apiKey = {
            source = "env";
            provider = "default";
            id = "NVIDIA_API_KEY";
          };
          api = "openai-completions";
          models = [
            {
              id = "nvidia/nemotron-3.5-super-vl-120b-a12b";
              name = "Nemotron 3.5 Super VL 120B (NVIDIA)";
              reasoning = true;
            }
          ];
        };
      };
    };

    agents = {
      ownership = "explicit";
      defaults = {
        model = frontModel;
        subagents.model = subagentModel;
        systemAgent.agentId = "main";
        userTimezone = "Asia/Tokyo";
      };
      entries = {
        main = {
          workspace = "${stateDir}/workspace-main";
          model = frontModel;
          subagents.model = subagentModel;
        };
        siesta-safe = {
          workspace = "${stateDir}/workspace-siesta";
          model = {
            primary = "nvidia/nemotron-3.5-super-vl-120b-a12b";
            fallbacks = [
              "openrouter/meta/muse-ember-1.1"
              "google/gemini-4-helium"
            ];
          };
          sandbox = {
            mode = "all";
            workspaceAccess = "rw";
            docker = {
              image = "siesta-chart:latest";
              network = "none";
            };
          };
        };
      };
    };

    channels = {
      discord = {
        enabled = true;
        token = {
          source = "env";
          provider = "default";
          id = "DISCORD_BOT_TOKEN";
        };
        dmPolicy = "allowlist";
        allowFrom = [ ownerDiscordUserId ];
        groupPolicy = "allowlist";
        guilds = {
          ${discordGuildId} = {
            requireMention = true;
          };
        };
      };
    };

    # Note: OpenClaw 2026.10.5 route match supports channel, accountId, peer,
    # guildId, teamId, roles (no per-userId field inside a guild).
    # Owner DMs route to `main`; messages in the shared guild route to
    # sandboxed `siesta-safe`. Add a `roles` matcher if owner guild messages
    # should also route to `main`.
    bindings = [
      {
        type = "route";
        agentId = "main";
        comment = "Owner Discord DMs route to main";
        match = {
          channel = "discord";
          peer = {
            kind = "direct";
            id = ownerDiscordUserId;
          };
        };
      }
      {
        type = "route";
        agentId = "siesta-safe";
        comment = "Shared Discord guild routes to sandboxed siesta-safe";
        match = {
          channel = "discord";
          guildId = discordGuildId;
        };
      }
    ];

    plugins = {
      load = {
        paths = [
          "${stateDir}/plugins/openclaw-honcho/node_modules/@honcho-ai/openclaw-honcho"
        ];
      };
      entries = {
        memory-core = {
          enabled = true;
          config = {
            dreaming = {
              enabled = true;
              timezone = "Asia/Tokyo";
              frequency = "0 3 * * *";
            };
          };
        };
        "openclaw-honcho" = {
          enabled = true;
          hooks = {
            allowConversationAccess = true;
          };
          config = {
            baseUrl = "http://127.0.0.1:8010";
            workspaceId = "openclaw";
            peerName = "mitac";
          };
        };
      };
    };

    mcp = {
      servers = {
        teiki = {
          enabled = true;
          url = "http://localhost:8082/mcp";
          transport = "streamable-http";
        };
      };
    };

    gateway = {
      port = gatewayPort;
      mode = "local";
      bind = "loopback";
      auth = {
        mode = "none";
      };
    };

    cron = {
      enabled = true;
    };
  };

  skillReviewScript = pkgs.writeShellApplication {
    name = "openclaw-skill-review";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
    ];
    text = ''
      memory_dir="${stateDir}/workspace-main/memory"
      out_dir="${stateDir}/workspace-main/memory/skill-reviews"
      mkdir -p "$out_dir"

      if [[ ! -d "$memory_dir" ]]; then
        echo "openclaw-skill-review: $memory_dir does not exist; skipping"
        exit 0
      fi

      recent_files="$(find "$memory_dir" -maxdepth 2 -type f -name '*.md' -mtime -7 | sort)"
      if [[ -z "$recent_files" ]]; then
        echo "openclaw-skill-review: no memory logs modified in the last 7 days"
        exit 0
      fi

      report_file="$out_dir/$(date +%F).md"
      prompt="Review the following recent OpenClaw memory logs from the last 7 days and draft concise Pattern A skill proposals (trigger, steps, verification, why reusable). Write only grounded proposals supported by the logs.\n\nFiles:\n$recent_files"

      if command -v opencode-job >/dev/null 2>&1; then
        opencode-job --model fireworks/deepseek-v4p1-flash-1214 --timeout 300s "$prompt" > "$report_file"
      else
        echo "openclaw-skill-review: opencode-job not found on PATH; cannot run review" >&2
        exit 1
      fi

      echo "openclaw-skill-review: wrote $report_file"
    '';
  };
in
{
  # Pin literal package-version string to avoid infinite recursion with pkgs.openclaw.version.
  nixpkgs.config.permittedInsecurePackages = [
    "openclaw-2026.10.5"
  ];

  environment.systemPackages = [
    pkgs.openclaw
  ];

  environment.variables = {
    OPENCLAW_NIX_MODE = "1";
    OPENCLAW_CONFIG_PATH = configPath;
    OPENCLAW_STATE_DIR = stateDir;
  };

  environment.etc."openclaw/openclaw.json".text = builtins.toJSON openclawConfig;

  systemd.services.openclaw-gateway = {
    description = "OpenClaw WebSocket Gateway";
    after = [
      "network-online.target"
      "docker.service"
      "honcho.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "simple";
      User = user;
      Group = group;
      WorkingDirectory = stateDir;
      Environment = [
        "HOME=${homeDir}"
        "OPENCLAW_NIX_MODE=1"
        "OPENCLAW_CONFIG_PATH=${configPath}"
        "OPENCLAW_STATE_DIR=${stateDir}"
        "PATH=${homeDir}/.local/bin:/run/current-system/sw/bin"
      ];
      EnvironmentFile = "-${envFile}";
      ExecStart = "${lib.getExe pkgs.openclaw} gateway run --port ${toString gatewayPort}";
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.openclaw-skill-review = {
    description = "Weekly OpenClaw memory log review for Pattern A skill proposals";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = group;
      WorkingDirectory = stateDir;
      Environment = [
        "HOME=${homeDir}"
        "OPENCLAW_NIX_MODE=1"
        "OPENCLAW_CONFIG_PATH=${configPath}"
        "OPENCLAW_STATE_DIR=${stateDir}"
        "PATH=${homeDir}/.local/bin:/run/current-system/sw/bin"
      ];
      EnvironmentFile = "-${envFile}";
      ExecStart = lib.getExe skillReviewScript;
    };
  };

  systemd.timers.openclaw-skill-review = {
    description = "Run openclaw-skill-review every Sunday at 11:00 JST";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Sun *-*-* 11:00:00 Asia/Tokyo";
      Persistent = true;
    };
  };
}
