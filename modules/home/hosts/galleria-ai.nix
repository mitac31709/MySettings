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
    approvalMode = "allowlist";
    sandbox = {
      mode = "disabled";
    };
    attribution = {
      attributeCommitsToAgent = true;
      attributePRsToAgent = true;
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

  lmStudioSettings = {
    defaultContextLength = 8192;
    enableLocalService = true;
  };

  syncScript = pkgs.writeShellApplication {
    name = "galleria-sync-ai-config";
    runtimeInputs = [
      pkgs.coreutils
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

      # Codex TOML: prepend missing root-level defaults before any [table]
      # header so they remain at the top-level TOML scope (never touching auth.json).
      codex_config="$xdg_config/codex/config.toml"
      if [[ ! -L "$codex_config" ]]; then
        mkdir -p "$(dirname "$codex_config")"
        touch "$codex_config"
        header=""
        if ! grep -qE '^[[:space:]]*model[[:space:]]*=' "$codex_config"; then
          header+=$'model = "gpt-6.1-sol"\n'
        fi
        if ! grep -qE '^[[:space:]]*model_reasoning_effort[[:space:]]*=' "$codex_config"; then
          header+=$'model_reasoning_effort = "high"\n'
        fi
        if [[ -n "$header" ]]; then
          tmp="$(mktemp "$(dirname "$codex_config")/.config.toml.XXXXXX")"
          {
            printf '%s' "$header"
            cat "$codex_config"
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
    ];
    text = ''
      warn_vram() {
        printf '%s\n' \
          'WARNING: galleria has an RTX 4070 SUPER with 12GB VRAM.' \
          'Do NOT run LM Studio and TabbyAPI (or another large local' \
          'model server) at the same time — the second stack will OOM' \
          'or thrash. Stop one stack before starting another.'
      }

      check_conflicts() {
        local running=""
        if pgrep -f 'lmstudio|LM Studio' >/dev/null 2>&1; then
          running="$running lmstudio"
        fi
        if pgrep -f 'tabby|TabbyAPI' >/dev/null 2>&1; then
          running="$running tabby"
        fi
        if pgrep -f 'comfyui|ComfyUI' >/dev/null 2>&1; then
          running="$running comfyui"
        fi
        if pgrep -f 'llama-server' >/dev/null 2>&1; then
          running="$running llama-server"
        fi
        if [[ -n "$running" ]]; then
          echo "Already running:$running" >&2
          warn_vram >&2
        fi
      }

      exec_if_present() {
        local name="$1"
        shift
        if command -v "$name" >/dev/null 2>&1; then
          exec "$name" "$@"
        fi
        echo "galleria-ai-stack: '$name' is not on PATH." >&2
        echo "Install/start it manually, then re-run." >&2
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
          pgrep -a -f 'lmstudio|tabby|comfyui|llama-server|local-sec-agent' || echo "(none)"
          warn_vram
          ;;
        lmstudio)
          shift
          check_conflicts
          exec_if_present lmstudio "$@"
          ;;
        tabby)
          shift
          check_conflicts
          exec_if_present tabbyAPI "$@"
          ;;
        comfyui)
          shift
          check_conflicts
          exec_if_present comfyui "$@"
          ;;
        local-sec-agent)
          shift
          exec_if_present local-sec-agent "$@"
          ;;
        *)
          echo "Usage: galleria-ai-stack [status|lmstudio|tabby|comfyui|local-sec-agent]" >&2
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

  home.activation.syncGalleriaAiConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${syncScript}/bin/galleria-sync-ai-config || true
  '';
}
