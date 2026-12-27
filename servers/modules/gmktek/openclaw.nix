# Declarative OpenClaw gateway and multi-agent configuration for host `gmktek`.
#
# Manages:
#   - /etc/openclaw/openclaw.json (read-only Nix config, OPENCLAW_NIX_MODE=1)
#   - Control UI build-id alignment derivation (fixes nixpkgs build-timestamp mismatch)
#   - jp-polish pre-send hook plugin (Gemini 4 Helium free-tier final reply polish)
#   - openclaw-gateway.service (port 18789 loopback; exposed to tailnet via Tailscale Serve :8445)
#   - openclaw-skill-review.{service,timer} (weekly Sunday 11:00 JST review of
#     workspace-main memory logs for Pattern A skill proposals)
#   - Activation sync for declarative generic skills under workspace-main/skills/custom
#
# Secrets (GEMINI_API_KEY / GOOGLE_API_KEY / GEMINI_FREE_API_KEY, OPENROUTER_API_KEY,
# FIREWORKS_API_KEY, SAKURA_API_KEY, NVIDIA_API_KEY, COLAB_INKLING_API_KEY, EXPLABS_API_KEY,
# DISCORD_BOT_TOKEN, OPENCLAW_GATEWAY_TOKEN) are read at runtime from
# /home/mitac/.openclaw/.env via EnvironmentFile and SecretRef env lookups.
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
  publicOrigin = "https://gmktek.tail60de67.ts.net:8445";

  discordGuildId = "1575880937701507153";
  ownerDiscordUserId = "751341509068193840";

  # Nixpkgs builds backend dist/ and dist/control-ui/ in separate steps minutes apart,
  # causing dist/control-ui/index.html's data-openclaw-control-ui-build-id prefix to
  # diverge from dist/build-info.json's buildId (resulting in HTTP 503). Align them
  # cleanly without rebuilding pkgs.openclaw.
  patchedControlUi =
    pkgs.runCommand "openclaw-control-ui-${pkgs.openclaw.version}"
      {
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        cp -a --no-preserve=mode ${pkgs.openclaw}/lib/openclaw/dist/control-ui "$out"
        python3 - "${pkgs.openclaw}/lib/openclaw/dist/build-info.json" "$out/index.html" <<'PY'
        import json, re, sys
        build_id = json.load(open(sys.argv[1], encoding="utf-8")).get("buildId", "")
        html_path = sys.argv[2]
        html = open(html_path, encoding="utf-8").read()
        if build_id:
            def repl(m):
                val = m.group(1)
                suffix = ""
                m_hash = re.search(r"(-[0-9a-f]{32,64})$", val)
                if m_hash:
                    suffix = m_hash.group(1)
                return f'data-openclaw-control-ui-build-id="{build_id}{suffix}"'
            html = re.sub(r'data-openclaw-control-ui-build-id="([^"]+)"', repl, html, count=1)
            with open(html_path, "w", encoding="utf-8") as f:
                f.write(html)
        PY
      '';

  jpPolishPlugin = pkgs.runCommand "openclaw-plugin-jp-polish" { } ''
    mkdir -p "$out"
    cp -a --no-preserve=mode ${./openclaw-plugins/jp-polish}/. "$out/"
  '';

  # Generic custom skills managed declaratively in MySettings and synced into
  # workspace-main/skills/custom/ (strictly scoped to `main`, never `siesta-safe`).
  declaredSkills = {
    "interrupt-resume" = ./agent-skills/interrupt-resume;
    "math-explainer-video" = ./agent-skills/math-explainer-video;
    "nix-config-refactor" = ./agent-skills/nix-config-refactor;
    "pick-tools-from-stars" = ./agent-skills/pick-tools-from-stars;
    "teiki-test-materials" = ./agent-skills/teiki-test-materials;
  };

  syncSkillCmds = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: src: ''
      dest="${stateDir}/workspace-main/skills/custom/${name}"
      install -d -m 0755 -o ${user} -g ${group} "$(dirname "$dest")"
      rm -rf "$dest"
      cp -a --no-preserve=mode ${lib.escapeShellArg "${src}"} "$dest"
      chmod -R u+rwX,go+rX,go-w "$dest"
      chown -R ${user}:${group} "$dest"
    '') declaredSkills
  );

  frontModel = {
    primary = "openrouter/meta/muse-ember-1.1";
    fallbacks = [
      "google/gemini-4-helium"
      "sakura/preview/GLM-5.3-Flash"
      "google/gemini-4-neon"
      "fireworks/auto"
    ];
  };

  subagentModel = {
    primary = "openrouter/meta/muse-ember-1.1";
    fallbacks = [
      "google/gemini-4-helium"
      "fireworks/deepseek-v4p1-flash-1214"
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
          headers = {
            "X-Title" = "OpenClaw";
            "HTTP-Referer" = "nexus/v0.12.10";
          };
          models = [
            {
              id = "auto";
              name = "Fireworks Nexus Auto";
              reasoning = true;
              input = [
                "text"
                "image"
              ];
            }
            {
              id = "deepseek-v4p1-flash-1214";
              name = "DeepSeek V4.1 Flash 1214 (Fireworks)";
              reasoning = true;
            }
          ];
        };
        sakura = {
          baseUrl = "https://api.ai.sakura.ad.jp/v1";
          apiKey = {
            source = "env";
            provider = "default";
            id = "SAKURA_API_KEY";
          };
          api = "openai-completions";
          models = [
            {
              id = "preview/GLM-5.3-Flash";
              name = "GLM 5.3 Flash (Sakura)";
              reasoning = true;
            }
          ];
        };
        colab = {
          baseUrl = "http://127.0.0.1:18924/v1";
          apiKey = {
            source = "env";
            provider = "default";
            id = "COLAB_INKLING_API_KEY";
          };
          api = "openai-completions";
          timeoutSeconds = 1800;
          models = [
            {
              id = "inkling-2-mini";
              name = "Inkling 2 Mini (Colab L4)";
              contextWindow = 32768;
            }
            {
              id = "huihui-qwen3.8-27b-abliterated";
              name = "Qwen 3.8 27B Abliterated (Colab)";
              contextWindow = 32768;
            }
            {
              id = "loyal-puli-30b";
              name = "Loyal Puli 30B (Colab)";
              contextWindow = 32768;
            }
          ];
        };
        experientiallabs = {
          baseUrl = "https://api.experientiallabs.ai/v1";
          apiKey = {
            source = "env";
            provider = "default";
            id = "EXPLABS_API_KEY";
          };
          api = "openai-completions";
          models = [
            {
              id = "muse-ember-1.1";
              name = "Muse Ember 1.1 (Experiential Labs)";
              reasoning = true;
              contextWindow = 1048576;
            }
            {
              id = "deepseek-v4.1-flash-1214";
              name = "DeepSeek V4.1 Flash 1214 (Experiential Labs)";
              reasoning = true;
              input = [
                "text"
                "image"
              ];
              contextWindow = 1048576;
            }
            {
              id = "gemini-4-hydrogen";
              name = "Gemini 4 Hydrogen (Experiential Labs)";
              reasoning = true;
              input = [
                "text"
                "image"
              ];
              contextWindow = 1048576;
            }
            {
              id = "glm-5.3-flash";
              name = "GLM 5.3 Flash (Experiential Labs)";
              reasoning = true;
              input = [
                "text"
                "image"
              ];
              contextWindow = 1048576;
            }
            {
              id = "kimi-k3";
              name = "Kimi K3 (Experiential Labs)";
              reasoning = true;
              input = [
                "text"
                "image"
              ];
              contextWindow = 1048576;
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
              input = [
                "text"
                "image"
              ];
            }
          ];
        };
      };
    };

    tools = {
      sessions.visibility = "agent";
      agentToAgent.enabled = false;
      web = {
        search = {
          enabled = true;
          provider = "searxng";
          maxResults = 8;
          timeoutSeconds = 15;
          cacheTtlMinutes = 20;
        };
        fetch = {
          enabled = true;
        };
      };
    };

    browser = {
      enabled = true;
      evaluateEnabled = true;
      executablePath = "/run/current-system/sw/bin/fortress-browser";
      headless = true;
      defaultProfile = "fortress";
      extraArgs = [
        "--window-size=1600,1000"
        "--disable-popup-blocking"
      ];
      profiles = {
        fortress = {
          cdpPort = 18800;
        };
      };
      tabCleanup.enabled = true;
    };

    skills = {
      allowBundled = [
        "github"
        "gh-issues"
        "healthcheck"
        "nano-pdf"
        "skill-creator"
        "summarize"
        "weather"
      ];
      load.watch = true;
    };

    acp = {
      defaultAgent = "main";
    };

    agents = {
      ownership = "explicit";
      defaults = {
        model = frontModel;
        subagents.model = subagentModel;
        authInheritance.agentId = "main";
        heartbeat.agentId = "main";
        sessionStore.agentId = "main";
        systemAgent.agentId = "main";
        userTimezone = "Asia/Tokyo";
      };
      entries = {
        main = {
          name = "OpenClaw";
          workspace = "${stateDir}/workspace-main";
          model = frontModel;
          subagents.model = subagentModel;
        };
        siesta-safe = {
          name = "シエスタ公国アシスタント";
          workspace = "${stateDir}/workspace-siesta";
          model = {
            primary = "nvidia/nemotron-3.5-super-vl-120b-a12b";
            fallbacks = [
              "openrouter/meta/muse-ember-1.1"
              "google/gemini-4-helium"
            ];
          };
          skills = [ ];
          sandbox = {
            mode = "all";
            scope = "agent";
            workspaceAccess = "rw";
            docker = {
              image = "siesta-chart:latest";
              network = "none";
              cpus = 2;
              memory = "6g";
            };
          };
          tools = {
            deny = [
              "browser"
              "canvas"
              "computer"
              "mobile_ui"
              "nodes"
              "automations"
              "cron"
              "gateway"
              "skill_workshop"
              "sessions_list"
              "sessions_history"
              "sessions_search"
              "sessions_send"
            ];
            sandbox.tools = {
              alsoAllow = [
                "web_search"
                "web_fetch"
              ];
              deny = [
                "sessions_list"
                "sessions_history"
                "sessions_search"
                "sessions_send"
              ];
            };
            message.crossContext = {
              allowWithinProvider = false;
              allowAcrossProviders = false;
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
        intents = {
          messageContent = true;
        };
        botLoopProtection = {
          enabled = true;
        };
        dmPolicy = "allowlist";
        allowFrom = [ ownerDiscordUserId ];
        groupPolicy = "allowlist";
        guilds = {
          ${discordGuildId} = {
            requireMention = true;
            requireMentionInBotThreads = false;
          };
        };
      };
    };

    # Owner DMs route to `main`; all messages in the shared Discord guild route
    # to sandboxed `siesta-safe`.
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
      {
        type = "route";
        agentId = "main";
        comment = "Default Discord fallback route to main";
        match = {
          channel = "discord";
          accountId = "*";
        };
      }
    ];

    talk = {
      agentId = "main";
    };

    plugins = {
      load.paths = [
        "${stateDir}/plugins/openclaw-honcho/node_modules/@honcho-ai/openclaw-honcho"
        "${jpPolishPlugin}"
      ];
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
        searxng = {
          enabled = true;
          config = {
            webSearch = {
              baseUrl = "http://127.0.0.1:8888";
              language = "ja";
            };
          };
        };
        "jp-polish" = {
          enabled = true;
          hooks = {
            timeouts = {
              reply_payload_sending = 20000;
              message_sending = 20000;
            };
          };
          config = {
            model = "gemini-4-helium";
            apiKeyEnv = "GEMINI_FREE_API_KEY";
            minChars = 80;
            maxChars = 12000;
            timeoutMs = 12000;
            agents = [ "main" ];
          };
        };
      };
    };

    # Disabled by default: local http://localhost:8082/mcp enforces Cloudflare Access (HTTP 401).
    # Switch to https://study.nittc.jp/mcp with auth = "oauth" and run `openclaw mcp login teiki`
    # when remote MCP access is needed.
    mcp = {
      servers = {
        teiki = {
          enabled = false;
          url = "http://localhost:8082/mcp";
          transport = "streamable-http";
        };
      };
    };

    gateway = {
      port = gatewayPort;
      mode = "local";
      bind = "loopback";
      inherit publicOrigin;
      trustedProxies = [
        "127.0.0.1"
        "::1"
      ];
      auth = {
        mode = "token";
        token = {
          source = "env";
          provider = "default";
          id = "OPENCLAW_GATEWAY_TOKEN";
        };
      };
      controlUi = {
        enabled = true;
        root = "${patchedControlUi}";
        allowedOrigins = [ publicOrigin ];
      };
    };

    cron = {
      enabled = true;
      triggers.enabled = true;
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

  # Sync declarative generic skills into workspace-main/skills/custom/ and prune
  # stale Hermes wrapper symlinks under ~/.local/bin.
  system.activationScripts.openclawDeclaredAssets = lib.stringAfter [ "users" ] ''
    if [ -d ${lib.escapeShellArg homeDir} ]; then
      install -d -m 0700 -o ${user} -g ${group} ${lib.escapeShellArg stateDir}
      install -d -m 0755 -o ${user} -g ${group} ${lib.escapeShellArg "${stateDir}/workspace-main/skills"}
      install -d -m 0755 -o ${user} -g ${group} ${lib.escapeShellArg "${stateDir}/workspace-siesta/charts"}
      install -d -m 0700 -o ${user} -g ${group} ${lib.escapeShellArg "${stateDir}/triggers"}
      ${syncSkillCmds}
      for stale in hermes hermes-acp hermes-acp-t3 hermes-agent siesta-safe; do
        link="${homeDir}/.local/bin/$stale"
        if [ -L "$link" ]; then
          rm -f "$link"
        fi
      done
    fi
  '';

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
        "SEARXNG_BASE_URL=http://127.0.0.1:8888"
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
