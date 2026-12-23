# Declarative AI agent skills & Ponytail plugin configuration.
# Sources are pinned via flake inputs (updated together by `flake-update`) and
# fanned out to ~/.agents/skills, Claude Code, Codex, OpenCode, Cursor,
# Antigravity CLI / T3 Code, and Hermes Agent.
{
  inputs,
  lib,
  pkgs,
  ...
}:

let
  # Map of <skill-name> -> store path containing SKILL.md.
  # Add new flake-pinned skills here to fan them out to all agents.
  declaredSkills =
    (lib.genAttrs [
      "ponytail"
      "ponytail-audit"
      "ponytail-debt"
      "ponytail-gain"
      "ponytail-help"
      "ponytail-review"
    ] (name: "${inputs.ponytail}/skills/${name}"))
    // (lib.genAttrs [
      "agent-desktop"
      "agent-desktop-linux"
    ] (name: "${inputs.agent-desktop-skills}/skills/${name}"))
    // (lib.genAttrs [
      "afk"
      "better-accessibility"
      "better-colors"
      "better-interface"
      "better-layout"
      "better-motion"
      "better-typography"
      "better-ui"
      "better-writing"
      "break"
      "build-design"
      "explain-interface"
      "interface-review"
      "state-machine"
      "upskill"
      "variant"
    ] (name: "${inputs.jakubkrehel-skills}/skills/${name}"))
    // {
      "ops-advisor" = ./skills/ops-advisor;
      "power-improve-loop" = ./skills/power-improve-loop;
      "interrupt-resume" = ../../../servers/modules/gmktek/hermes-skills/interrupt-resume;
      "math-explainer-video" = ../../../servers/modules/gmktek/hermes-skills/math-explainer-video;
      "nix-config-refactor" = ../../../servers/modules/gmktek/hermes-skills/nix-config-refactor;
      "pick-tools-from-stars" = ../../../servers/modules/gmktek/hermes-skills/pick-tools-from-stars;
      "teiki-test-materials" = ../../../servers/modules/gmktek/hermes-skills/teiki-test-materials;
    };

  opsAdvisorCollect = pkgs.writeShellApplication {
    name = "ops-advisor-collect";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      findutils
      gawk
      gnugrep
      gnused
      jq
      ripgrep
      sqlite
    ];
    text = builtins.readFile ./skills/ops-advisor/scripts/collect.sh;
  };

  skillNames = builtins.attrNames declaredSkills;

  # Target directories whose entries can be managed directly via home.file.
  skillTargetDirs = [
    ".agents/skills"
    ".config/claude/skills"
    ".gemini/config/skills"
    ".local/share/hermes/skills"
  ];

  skillFiles = lib.foldl' (
    acc: dir:
    acc
    // (lib.mapAttrs' (
      name: src:
      lib.nameValuePair "${dir}/${name}" {
        source = src;
        force = true;
      }
    ) declaredSkills)
  ) { } skillTargetDirs;

  # Shared global instructions fanned out to all CLI / T3 Code agents.
  globalRuleFile = ./rules/global.md;
  globalRuleTargets = [
    ".gemini/GEMINI.md"
    ".gemini/config/GEMINI.md"
    ".config/claude/CLAUDE.md"
    ".config/codex/AGENTS.md"
    ".config/opencode/AGENTS.md"
  ];
  globalRuleFiles = lib.genAttrs globalRuleTargets (_: {
    source = globalRuleFile;
    force = true;
  });

  managedDirs = (lib.concatMap (dir: map (name: "${dir}/${name}") skillNames) skillTargetDirs) ++ [
    ".local/share/hermes/plugins/ponytail"
    ".gemini/config/plugins/ponytail"
  ];

  ponytailRoot = "${inputs.ponytail}";

  syncScript = pkgs.writeShellApplication {
    name = "agent-skills-sync-declared-config";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.jq
      pkgs.yq-go
    ];
    text = ''
      ponytail_root=${lib.escapeShellArg ponytailRoot}
      skill_names=(${lib.concatMapStringsSep " " lib.escapeShellArg skillNames})
      xdg_config="''${XDG_CONFIG_HOME:-$HOME/.config}"
      xdg_data="''${XDG_DATA_HOME:-$HOME/.local/share}"
      claude_dir="''${CLAUDE_CONFIG_DIR:-$xdg_config/claude}"
      codex_dir="''${CODEX_HOME:-$xdg_config/codex}"
      hermes_dir="''${HERMES_HOME:-$xdg_data/hermes}"
      t3_home="''${T3CODE_HOME:-$xdg_data/t3}"

      atomic_write_stdin() {
        local path="$1"
        local dir tmp
        dir="$(dirname "$path")"
        mkdir -p "$dir"
        tmp="$(mktemp "$dir/.$(basename "$path").XXXXXX")"
        if ! cat >"$tmp"; then
          rm -f "$tmp"
          return 1
        fi
        chmod 0600 "$tmp"
        mv "$tmp" "$path"
      }

      sync_json_file() {
        local path="$1" jq_filter="$2"
        shift 2
        if [[ -L "$path" ]]; then
          return 0
        fi
        local existing='{}' file_exists=0
        if [[ -f "$path" ]]; then
          file_exists=1
          if [[ -s "$path" ]]; then
            existing="$(jq -c '.' "$path")"
          fi
        fi
        local merged
        merged="$(jq -c "$@" "$jq_filter" <<<"$existing")"
        if ((file_exists == 1)) && jq -ne --argjson a "$existing" --argjson b "$merged" '$a == $b' >/dev/null; then
          return 0
        fi
        jq --indent 2 '.' <<<"$merged" | atomic_write_stdin "$path"
      }

      # 1. Cursor hooks (~/.cursor/hooks.json)
      # shellcheck disable=SC2016
      sync_json_file "$HOME/.cursor/hooks.json" '
        (if has("version") then . else .version = 1 end)
        | .hooks = (.hooks // {})
        | .hooks.sessionStart = (
            [(.hooks.sessionStart // [])[] | select((type == "object" and ((.command // "") | tostring | contains("ponytail-activate.js"))) | not)]
            + [{ command: ("node \"" + $root + "/hooks/ponytail-activate.js\""), timeout: 15 }]
          )
        | .hooks.beforeSubmitPrompt = (
            [(.hooks.beforeSubmitPrompt // [])[] | select((type == "object" and ((.command // "") | tostring | contains("ponytail-mode-tracker.js"))) | not)]
            + [{ command: ("node \"" + $root + "/hooks/ponytail-mode-tracker.js\""), timeout: 15 }]
          )
      ' --arg root "$ponytail_root"

      # 2. OpenCode (~/.config/opencode/opencode.json)
      # shellcheck disable=SC2016
      sync_json_file "$xdg_config/opencode/opencode.json" '
        .plugins = (
          [
            (.plugins // [])[]
            | select(
                (type == "string" and (
                  . == ($root + "/.opencode/plugins")
                  or . == "@dietrichgebert/ponytail"
                  or (endswith("/.opencode/plugins") and (contains("ponytail") or startswith("/nix/store/")))
                ))
                | not
              )
          ]
          + [$root + "/.opencode/plugins"]
        )
        | .provider = (.provider // {})
        | .provider["colab-inkling"] = {
            npm: "@ai-sdk/openai-compatible",
            name: "Google Colab (Inkling 2 Mini)",
            options: {
              baseURL: "http://127.0.0.1:18924/v1",
              apiKey: "colab-local",
              timeout: 600000
            },
            models: {
              "inkling-2-mini": {
                name: "Inkling 2 Mini (Colab On-Demand)",
                tool_call: true,
                reasoning: true,
                limit: {
                  context: 32768,
                  output: 8192
                }
              },
              "huihui-qwen3.8-27b-abliterated": {
                name: "Huihui Qwen3.8 27B Abliterated (Colab On-Demand)",
                tool_call: true,
                reasoning: true,
                limit: {
                  context: 32768,
                  output: 8192
                }
              },
              "loyal-puli-30b": {
                name: "Loyal Puli 30B Ternary (Colab On-Demand)",
                tool_call: true,
                reasoning: true,
                limit: {
                  context: 32768,
                  output: 8192
                }
              }
            }
          }
      ' --arg root "$ponytail_root"

      # 3. Claude Code ($CLAUDE_CONFIG_DIR/settings.json)
      sync_json_file "$claude_dir/settings.json" '
        .extraKnownMarketplaces = ((.extraKnownMarketplaces // {}) | .ponytail = { source: { source: "github", repo: "DietrichGebert/ponytail" } })
        | .enabledPlugins = ((.enabledPlugins // {}) | if has("ponytail@ponytail") then . else .["ponytail@ponytail"] = true end)
      '

      # 4. Codex ($CODEX_HOME/config.toml)
      sync_codex_config() {
        local path="$codex_dir/config.toml"
        if [[ -L "$path" ]]; then
          return 0
        fi
        local data='{}'
        if [[ -f "$path" && -s "$path" ]]; then
          data="$(yq -p toml -o json '.' "$path" | jq -c 'if type == "object" then . else {} end')"
        fi
        local additions=""
        if ! jq -e '(.marketplaces // {}) | type == "object" and has("ponytail")' <<<"$data" >/dev/null; then
          additions+=$'\n[marketplaces.ponytail]\nsource_type = "git"\nsource = "https://github.com/DietrichGebert/ponytail.git"\n'
        fi
        if ! jq -e '(.plugins // {}) | type == "object" and has("ponytail@ponytail")' <<<"$data" >/dev/null; then
          additions+=$'\n[plugins."ponytail@ponytail"]\nenabled = true\n'
        fi
        if [[ -n "$additions" ]]; then
          {
            if [[ -f "$path" && -s "$path" ]]; then
              # Trim trailing blank newlines before appending, matching Python rstrip("\n") + "\n".
              awk '{ lines[NR] = $0 } END { last = NR; while (last > 0 && lines[last] == "") last--; for (i = 1; i <= last; i++) print lines[i] }' "$path"
            fi
            printf '%s' "$additions"
          } | atomic_write_stdin "$path"
        fi
      }
      sync_codex_config

      # 5. Hermes Agent ($HERMES_HOME/config.yaml)
      sync_hermes_config() {
        local path="$hermes_dir/config.yaml"
        if [[ -L "$path" || ! -d "$hermes_dir" ]]; then
          return 0
        fi
        local data='{}'
        if [[ -f "$path" && -s "$path" ]]; then
          data="$(yq -o json '.' "$path")"
          if ! jq -e 'type == "object" or type == "null"' <<<"$data" >/dev/null; then
            return 0
          fi
          data="$(jq -c '. // {}' <<<"$data")"
        fi
        if jq -e '(.plugins | type == "object") and ((.plugins.enabled // []) | type == "array") and ((.plugins.enabled // []) | index("ponytail") != null)' <<<"$data" >/dev/null; then
          return 0
        fi
        if [[ ! -f "$path" ]] || ! grep -qE '^plugins[[:space:]]*:' "$path"; then
          {
            if [[ -f "$path" && -s "$path" ]]; then
              awk '{ lines[NR] = $0 } END { last = NR; while (last > 0 && lines[last] == "") last--; for (i = 1; i <= last; i++) print lines[i] }' "$path"
            fi
            printf 'plugins:\n  enabled:\n    - ponytail\n'
          } | atomic_write_stdin "$path"
        else
          yq '
            .plugins = ((.plugins | select(tag == "!!map")) // {})
            | .plugins.enabled = ((.plugins.enabled // []) + ["ponytail"])
          ' "$path" | atomic_write_stdin "$path"
        fi
      }
      sync_hermes_config

      # 6. T3 Code Antigravity provider skills & global rule ($T3CODE_HOME/userdata/providers/antigravity/*/config)
      sync_t3_antigravity_skills() {
        local -a roots=("$t3_home")
        if [[ "$HOME/.t3" != "$t3_home" ]]; then
          roots+=("$HOME/.t3")
        fi
        local root cfg_dir skills_dir name target link rule_target rule_link
        shopt -s nullglob
        for root in "''${roots[@]}"; do
          for cfg_dir in "$root"/userdata/providers/antigravity/*/config; do
            [[ -d "$cfg_dir" ]] || continue
            skills_dir="$cfg_dir/skills"
            mkdir -p "$skills_dir"
            for name in "''${skill_names[@]}"; do
              target="$HOME/.agents/skills/$name"
              link="$skills_dir/$name"
              if [[ -L "$link" ]]; then
                if [[ "$(readlink "$link")" == "$target" ]]; then
                  continue
                fi
                rm -f "$link"
              elif [[ -e "$link" ]]; then
                continue
              fi
              ln -s "$target" "$link"
            done
            rule_target="$HOME/.gemini/GEMINI.md"
            rule_link="$cfg_dir/GEMINI.md"
            if [[ -e "$rule_target" ]]; then
              if [[ -L "$rule_link" && "$(readlink "$rule_link")" == "$rule_target" ]]; then
                :
              elif [[ ! -e "$rule_link" || -L "$rule_link" ]]; then
                ln -sfn "$rule_target" "$rule_link"
              fi
            fi
          done
        done
      }
      sync_t3_antigravity_skills
    '';
  };
in
{
  home = {
    packages = [ opsAdvisorCollect ];

    file =
      skillFiles
      // globalRuleFiles
      // {
        # Hermes Agent & Antigravity CLI native plugin directories from the pinned flake input.
        ".local/share/hermes/plugins/ponytail" = {
          source = inputs.ponytail;
          force = true;
        };
        ".gemini/config/plugins/ponytail" = {
          source = inputs.ponytail;
          force = true;
        };
      };

    activation = {
      # Replace pre-existing real directories (from earlier imperative `npx skills` /
      # `git clone` installs) before Home Manager's link check so `.backup` copies
      # don't linger inside plugin/skill scan directories.
      cleanupImperativeAgentSkills = lib.hm.dag.entryBefore [ "checkLinkTargets" ] ''
        for rel in ${lib.concatMapStringsSep " " lib.escapeShellArg managedDirs}; do
          target="$HOME/$rel"
          if [ -d "$target" ] && [ ! -L "$target" ]; then
            $DRY_RUN_CMD rm -rf "$target"
          fi
        done
      '';

      syncAgentSkillsConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        ${syncScript}/bin/agent-skills-sync-declared-config || true
      '';
    };
  };
}
