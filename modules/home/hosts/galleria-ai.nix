# galleria AI layer: LM Studio / VOICEVOX packages, writable AI-agent
# config sync (Cursor MCP + CLI config, Gemini/Antigravity MCP, Codex
# TOML, LM Studio settings), and the `galleria-ai-stack` launcher.
#
# Gated on `flakeTarget == "galleria"` (see galleria.nix): no effect on
# chromebook/vaio. No secrets/tokens are declared here; activation syncs
# merge only the declared non-secret keys into the live writable files.
# Note: plain `llama-cpp` is already provided by
# modules/home/agents/local-llm.nix (feature-gated); a CUDA build of
# llama.cpp is not added here because no verified
# `llama-cpp-cuda`-style attribute exists in this repo's pinned
# nixpkgs — enable the local-llm feature or a CUDA variant separately
# if/when one is verified.
{
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  agentDesktop = pkgs.callPackage ../../../pkgs/agent-desktop { };

  cursorMcp = {
    mcpServers = {
      figma = {
        url = "https://mcp.figma.com/mcp";
      };
    };
  };

  cursorCliConfig = {
    version = 1;
    editor = {
      vimMode = false;
    };
    display = {
      showLineNumbers = false;
      showThinkingBlocks = false;
      showStatusIndicators = false;
      showStatusLineRunningTime = false;
    };
    notifications = true;
    hints = true;
    modelSlashCommands = true;
    rewind = true;
    hasChangedDefaultModel = false;
    permissions = {
      allow = [ "Shell(ls)" ];
      deny = [ ];
    };
    approvalMode = "allowlist";
    sandbox = {
      mode = "disabled";
      networkAccess = "user_config_with_defaults";
    };
    attribution = {
      attributeCommitsToAgent = true;
      attributePRsToAgent = true;
    };
    runEverythingSettingsPromptStreak = 0;
    network = {
      useHttp1ForAgent = false;
    };
  };

  geminiMcpConfig = {
    mcpServers = {
      "agent-desktop" = {
        command = "${agentDesktop}/bin/agent-desktop";
        args = [
          "mcp"
          "--headed"
        ];
      };
    };
  };

  # Non-secret LM Studio defaults matching live Windows `~/.lmstudio/settings.json`
  # (never declares hfSearchToken / hfDownloadToken).
  lmStudioSettings = {
    language = "en";
    defaultContextLength = {
      type = "custom";
      value = 8192;
    };
    enableLocalService = true;
    autoLoadBundledLLM = true;
    useLlamaCppEngineProtocolRuntime3 = true;
    useHFProxy = true;
    modelLoadingGuardrails = {
      mode = "high";
      customThresholdBytes = 4294967296;
      alwaysAllowLoadAnyway = false;
    };
    sidebar = {
      showButtonNames = false;
      monochromeSidebarIcons = true;
    };
    chat = {
      unloadPreviousModelOnSelect = true;
      aiNamingMode = "auto";
      autoExpandReasoningBlocks = false;
      reasoningBlocksVignette = true;
      scrollLastMessageToTop = "scrollToTopNoLatch";
    };
    developer = {
      allowDevelopmentPlugins = true;
      unloadPreviousJITModelOnLoad = true;
      jitModelTTL = {
        enabled = true;
        ttlSeconds = 3600;
      };
      autoUpdateExtensionPacks = true;
      autoDeleteExtensionPacks = true;
      separateReasoningContentInAPI = true;
      apiPredictionHistoryEviction = {
        type = "time";
        ttlDays = 30;
      };
    };
    ui = {
      contextDisplayMode = "percentage";
      appNavigationBarPosition = "left";
    };
  };

  syncScript = pkgs.writeShellApplication {
    name = "galleria-sync-ai-config";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.jsonc-merge
    ];
    text = ''
      xdg_config="''${XDG_CONFIG_HOME:-$HOME/.config}"

      jsonc-merge \
        "$HOME/.cursor/mcp.json" '${builtins.toJSON cursorMcp}' \
        "$HOME/.cursor/cli-config.json" '${builtins.toJSON cursorCliConfig}' \
        "$HOME/.gemini/config/mcp_config.json" '${builtins.toJSON geminiMcpConfig}' \
        "$HOME/.lmstudio/settings.json" '${builtins.toJSON lmStudioSettings}'

      # When Disk 2 (E:) is mounted at /mnt/games-ai, point LM Studio's
      # downloadsFolder at the existing 29.6 GiB model library automatically.
      if [[ -d /mnt/games-ai/lmstudio ]]; then
        jsonc-merge "$HOME/.lmstudio/settings.json" '{"downloadsFolder":"/mnt/games-ai/lmstudio"}'
      fi

      # Codex TOML: prepend missing root-level defaults before any [table]
      # header and append missing [features]/[memories] sections (never touching auth.json).
      codex_config="$xdg_config/codex/config.toml"
      if [[ ! -L "$codex_config" ]]; then
        mkdir -p "$(dirname "$codex_config")"
        touch "$codex_config"
        root_toml="$(awk '/^[[:space:]]*\[/{exit} {print}' "$codex_config")"
        header=""
        if ! printf '%s\n' "$root_toml" | grep -qE '^[[:space:]]*model[[:space:]]*='; then
          header+=$'model = "gpt-6.1-sol"\n'
        fi
        if ! printf '%s\n' "$root_toml" | grep -qE '^[[:space:]]*model_reasoning_effort[[:space:]]*='; then
          header+=$'model_reasoning_effort = "high"\n'
        fi
        if ! printf '%s\n' "$root_toml" | grep -qE '^[[:space:]]*service_tier[[:space:]]*='; then
          header+=$'service_tier = "default"\n'
        fi
        footer=""
        if ! grep -qE '^[[:space:]]*\[features\][[:space:]]*$' "$codex_config"; then
          footer+=$'\n[features]\nmemories = true\n'
        fi
        if ! grep -qE '^[[:space:]]*\[memories\][[:space:]]*$' "$codex_config"; then
          footer+=$'\n[memories]\ngenerate_memories = true\nuse_memories = true\n'
        fi
        if [[ -n "$header" || -n "$footer" ]]; then
          tmp="$(mktemp "$(dirname "$codex_config")/.config.toml.XXXXXX")"
          {
            printf '%s' "$header"
            cat "$codex_config"
            printf '%s' "$footer"
          } >"$tmp"
          chmod 0600 "$tmp"
          mv -f "$tmp" "$codex_config"
        fi
      fi
    '';
  };

  aiStack = pkgs.writeShellApplication {
    name = "galleria-ai-stack";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.procps
      pkgs.systemd
    ];
    text = ''
      force=0
      if [[ "''${1:-}" == "--force" ]]; then
        force=1
        shift
      fi

      warn_vram() {
        printf '%s\n' \
          'WARNING: galleria has an RTX 4070 SUPER with 12GB VRAM.' \
          'Do NOT run LM Studio and TabbyAPI (or another large local' \
          'model server) at the same time — the second stack will OOM' \
          'or thrash. Stop one stack before starting another.'
      }

      has_other_proc() {
        local pattern="$1"
        local line pid cmd
        while IFS= read -r line; do
          pid="''${line%% *}"
          cmd="''${line#* }"
          [[ -z "$pid" || "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
          [[ "$cmd" == *galleria-ai-stack* ]] && continue
          return 0
        done < <(pgrep -af "$pattern" 2>/dev/null || true)
        return 1
      }

      check_conflicts() {
        local running=""
        if has_other_proc 'lmstudio|LM Studio'; then
          running="$running lmstudio"
        fi
        if has_other_proc 'tabby|TabbyAPI'; then
          running="$running tabby"
        fi
        if has_other_proc 'comfyui|ComfyUI'; then
          running="$running comfyui"
        fi
        if has_other_proc 'llama-server'; then
          running="$running llama-server"
        fi
        if [[ -n "$running" ]]; then
          echo "Already running:$running" >&2
          warn_vram >&2
          if [[ "$force" -ne 1 ]]; then
            echo "Refusing to launch a second GPU stack (pass --force before the subcommand to override)." >&2
            exit 1
          fi
        fi
      }

      run_protected() {
        if command -v systemd-run >/dev/null 2>&1; then
          exec systemd-run --user --scope -p ManagedOOMPreference=avoid -- "$@"
        fi
        exec "$@"
      }

      exec_if_present() {
        local name="$1"
        shift
        if command -v "$name" >/dev/null 2>&1; then
          run_protected "$name" "$@"
        fi
        echo "galleria-ai-stack: '$name' is not on PATH." >&2
        echo "Install/start it manually, then re-run." >&2
        exit 1
      }

      run_project_stack() {
        local label="$1"
        local env_dir="$2"
        local default_dir="$3"
        local entrypoint="$4"
        shift 4
        local dir="''${env_dir:-$default_dir}"
        if [[ -f "$dir/$entrypoint" ]]; then
          cd "$dir"
          if [[ -x "$dir/.venv/bin/python" ]]; then
            run_protected "$dir/.venv/bin/python" "$entrypoint" "$@"
          elif command -v uv >/dev/null 2>&1; then
            run_protected uv run python "$entrypoint" "$@"
          else
            run_protected python3 "$entrypoint" "$@"
          fi
        fi
        echo "galleria-ai-stack: $label not found at '$dir/$entrypoint'." >&2
        echo "Clone it to $default_dir or set the corresponding *_DIR environment variable." >&2
        exit 1
      }

      case "''${1:-status}" in
        status)
          echo "== galleria AI stacks (RTX 4070 SUPER, 12GB VRAM) =="
          if command -v nvidia-smi >/dev/null 2>&1; then
            nvidia-smi --query-gpu=name,memory.used,memory.total \
              --format=csv,noheader || true
          else
            echo "nvidia-smi not found"
          fi
          echo "-- processes --"
          pgrep -a -f 'lmstudio|tabby|comfyui|llama-server|local-sec-agent|voicevox' || echo "(none)"
          warn_vram
          ;;
        lmstudio)
          shift
          check_conflicts
          exec_if_present lmstudio "$@"
          ;;
        lms)
          shift
          exec_if_present lms "$@"
          ;;
        voicevox)
          shift
          exec_if_present voicevox "$@"
          ;;
        tabby)
          shift
          check_conflicts
          if command -v tabbyAPI >/dev/null 2>&1; then
            run_protected tabbyAPI "$@"
          fi
          run_project_stack "TabbyAPI" "''${TABBY_DIR:-}" "$HOME/Projects/tabbyAPI" "main.py" "$@"
          ;;
        comfyui)
          shift
          check_conflicts
          if command -v comfyui >/dev/null 2>&1; then
            run_protected comfyui "$@"
          fi
          default_comfy="$HOME/Projects/ComfyUI"
          if [[ ! -f "$default_comfy/main.py" && -f /mnt/games-ai/ComfyUI/main.py ]]; then
            default_comfy="/mnt/games-ai/ComfyUI"
          fi
          run_project_stack "ComfyUI" "''${COMFYUI_DIR:-}" "$default_comfy" "main.py" "$@"
          ;;
        local-sec-agent)
          shift
          # Linux port of D:\Prog\local-sec-agent\scripts\start-dsh.ps1:
          # runs DeepSeek Harness (dsh) with the cursor_agent plugin on localhost.
          host="127.0.0.1"
          port="3080"
          trusted_hosts=()
          while [[ $# -gt 0 ]]; do
            case "$1" in
              --host)
                host="''${2:?--host requires a value}"
                shift 2
                ;;
              --port)
                port="''${2:?--port requires a value}"
                shift 2
                ;;
              --trusted-host)
                trusted_hosts+=("''${2:?--trusted-host requires a value}")
                shift 2
                ;;
              --local-only)
                host="127.0.0.1"
                shift
                ;;
              *)
                echo "Usage: galleria-ai-stack local-sec-agent [--host 127.0.0.1] [--port 3080] [--trusted-host host:port]" >&2
                exit 2
                ;;
            esac
          done
          if [[ "$host" == "0.0.0.0" || "$host" == "*" ]]; then
            echo "Refusing --host $host (dsh exposes local tools; keep on 127.0.0.1 and use a reverse proxy + --trusted-host)." >&2
            exit 1
          fi
          repo_root="''${LOCAL_SEC_AGENT_DIR:-}"
          if [[ -z "$repo_root" ]]; then
            for cand in "$HOME/Projects/local-sec-agent" "/mnt/data-d/Prog/local-sec-agent"; do
              if [[ -f "$cand/dsh-plugins/cursor-agent/cordis.yml" ]]; then
                repo_root="$cand"
                break
              fi
            done
          fi
          patch="$repo_root/dsh-plugins/cursor-agent/cordis.yml"
          plugin_dir="$repo_root/dsh-plugins/cursor-agent"
          if [[ -z "$repo_root" || ! -f "$patch" ]]; then
            echo "galleria-ai-stack: local-sec-agent plugin not found (checked ~/Projects/local-sec-agent and /mnt/data-d/Prog/local-sec-agent)." >&2
            echo "Set LOCAL_SEC_AGENT_DIR to your local-sec-agent checkout." >&2
            exit 1
          fi
          if ! command -v npx >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
            echo "galleria-ai-stack: Node.js (npm/npx) is required for local-sec-agent." >&2
            exit 1
          fi
          if [[ ! -d "$plugin_dir/node_modules" ]]; then
            echo "Installing dsh-plugins/cursor-agent dependencies..."
            (cd "$plugin_dir" && npm install)
          fi
          dsh_args=(
            --yes '@deepseek-ai/dsh@0.2.0-rc.2' web
            --patch "$patch"
            --host "$host"
            --port "$port"
            --no-open
          )
          for th in "''${trusted_hosts[@]}"; do
            dsh_args+=(--trusted-host "$th")
          done
          cd "$repo_root"
          run_protected npx "''${dsh_args[@]}"
          ;;
        *)
          echo "Usage: galleria-ai-stack [--force] [status|lmstudio|lms|voicevox|tabby|comfyui|local-sec-agent]" >&2
          exit 2
          ;;
      esac
    '';
  };
in
lib.mkIf (flakeTarget == "galleria") {
  home.packages = [
    pkgs.lmstudio
    pkgs.voicevox
    aiStack
  ];

  home.activation.syncGalleriaAiConfig =
    lib.hm.dag.entryAfter [ "writeBoundary" "syncAgentSkillsConfig" ]
      ''
        ${syncScript}/bin/galleria-sync-ai-config || true
      '';
}
