# galleria dev layer: toolchains/CLIs, git/gh/ssh aliases, writable
# editor config sync (VS Code/Cursor/Zed/Windsurf via jsonc-merge),
# and the editor-extension installer helper.
#
# Gated on `flakeTarget == "galleria"` (see galleria.nix): no effect on
# chromebook/vaio. No secrets are declared here; editor settings are
# deep-merged into the writable live files at activation time, exactly
# like modules/home/agents/cursor.nix.
{
  config,
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  vscodeSettings = {
    "editor.tabSize" = 2;
    "editor.insertSpaces" = false;
    "files.eol" = "\n";
    "files.autoSave" = "afterDelay";
    "files.autoSaveDelay" = 3000;
    "files.autoGuessEncoding" = true;
    "editor.renderWhitespace" = "boundary";
    "editor.multiCursorLimit" = 100000;
    "diffEditor.ignoreTrimWhitespace" = false;
    "emmet.useInlineCompletions" = true;
    "files.associations" = {
      "*.json" = "jsonc";
    };
    "workbench.editorAssociations" = {
      "*.copilotmd" = "vscode.markdown.preview.editor";
      "{hexdiff}:/**/*.*" = "hexEditor.hexedit";
      "{git,gitlens}:/**/*.{md,csv}" = "default";
    };
    "git.autofetch" = true;
    "git.enableSmartCommit" = true;
    "git.confirmSync" = false;
    "git.openRepositoryInParentFolders" = "never";
    "gitlens.defaultDateLocale" = null;
    "gitlens.defaultDateFormat" = null;
    "gitlens.defaultTimeFormat" = null;
    "C_Cpp.default.compilerPath" = "";
    "cmake.configureOnOpen" = true;
    "cmake.pinnedCommands" = [
      "workbench.action.tasks.configureTaskRunner"
      "workbench.action.tasks.runTask"
    ];
    "cmake.showConfigureWithDebuggerNotification" = false;
    "cmake.showOptionsMovedNotification" = false;
    "chat.agent.enabled" = true;
    "chat.agent.maxRequests" = 50;
    "github.copilot.chat.agent.thinkingTool" = true;
    "github.copilot.chat.codesearch.enabled" = true;
    "github.copilot.nextEditSuggestions.enabled" = true;
    "github.copilot.chat.scopeSelection" = true;
    "github.copilot.chat.localeOverride" = "ja";
    "github.copilot.chat.commitMessageGeneration.instructions" = [
      "日本語で書いてください。"
    ];
    "githubCopilotApi.server.enabled" = true;
    "githubCopilotApi.server.defaultModel" = "gpt-5.2-codex";
    "remote.SSH.experimental.chat" = false;
    "remote.SSH.remotePlatform" = {
      MiraiServer = "linux";
    };
    "terminal.integrated.commandsToSkipShell" = [
      "psl.stepIn"
      "psl.stepOut"
      "psl.stepOver"
      "psl.sendToHostTerminal"
    ];
    "security.allowedUNCHosts" = [ "sshfs" ];
  };

  # Galleria-only Cursor keys, deep-merged into the same live
  # settings.json that modules/home/agents/cursor.nix also syncs
  # (jsonc-merge deep-merges, so `remote.SSH.remotePlatform` maps from
  # both modules combine instead of replacing each other).
  cursorSettings = {
    "workbench.colorTheme" = "Default Dark Modern";
    "window.commandCenter" = true;
    "workbench.editorAssociations" = {
      "{hexdiff}:/**/*.*" = "hexEditor.hexedit";
      "*.md" = "default";
      "*.csv" = "default";
    };
    "git.autofetch" = true;
    "git.confirmSync" = false;
    "git.enableSmartCommit" = true;
    "git.openRepositoryInParentFolders" = "never";
    "explorer.confirmDelete" = false;
    "explorer.confirmDragAndDrop" = false;
    "editor.unicodeHighlight.invisibleCharacters" = false;
    "editor.accessibilitySupport" = "off";
    "[json]" = {
      "editor.defaultFormatter" = "vscode.json-language-features";
    };
    "cursor.composer.textSizeScale" = 1.15;
    "cursor.composer.conversationDensity" = "detailed";
    "cursor.cpp.disabledLanguages" = [ "plaintext" ];
    "cursor.cpp.enablePartialAccepts" = true;
    "cursor.general.glassShowWarningNotifications" = true;
    "githubPullRequests.defaultMergeMethod" = "rebase";
    "python.createEnvironment.trigger" = "off";
    "claudeCode.preferredLocation" = "panel";
    "githubCopilotApi.server.enabled" = false;
    "cursorStats.currency" = "JPY";
    "terminal.integrated.commandsToSkipShell" = [
      "psl.stepIn"
      "psl.stepOut"
      "psl.stepOver"
      "psl.sendToHostTerminal"
    ];
    "tinymist.fontPaths" = [ ];
    "remote.SSH.remotePlatform" = {
      "153.126.151.179" = "linux";
      "192.168.1.50" = "linux";
    };
  };

  zedSettings = {
    base_keymap = "Cursor";
    vim_mode = false;
    theme = {
      mode = "system";
      light = "One Light";
      dark = "One Dark";
    };
    icon_theme = {
      mode = "system";
      light = "Zed (Default)";
      dark = "Zed (Default)";
    };
    ui_font_size = 16;
    buffer_font_size = 15;
    project_panel = {
      dock = "left";
    };
    git_panel = {
      tree_view = true;
    };
    diff_view_style = "split";
    cli_default_open_behavior = "new_window";
    session = {
      trust_all_worktrees = true;
    };
    edit_predictions = {
      provider = "copilot";
      codestral = {
        model = "codestral-latest";
      };
    };
    agent = {
      default_profile = "ask";
      default_model = {
        provider = "zed.dev";
        model = "gemini-4-argon";
        enable_thinking = true;
        effort = "MEDIUM";
      };
      favorite_models = [
        {
          provider = "zed.dev";
          model = "claude-sonnet-5-5";
          enable_thinking = true;
          effort = "high";
        }
        {
          provider = "zed.dev";
          model = "gpt-6.1-sol";
          enable_thinking = true;
          effort = "medium";
        }
        {
          provider = "zed.dev";
          model = "claude-haiku-5-5";
          enable_thinking = true;
          effort = "medium";
        }
        {
          provider = "zed.dev";
          model = "gpt-6-luna";
          enable_thinking = true;
          effort = "medium";
        }
        {
          provider = "zed.dev";
          model = "gemini-4-argon";
          enable_thinking = true;
          effort = "MEDIUM";
        }
      ];
      model_parameters = [ ];
    };
    agent_servers = {
      gemini = {
        type = "registry";
      };
      "github-copilot-cli" = {
        type = "registry";
        default_config_options = {
          allow_all = "on";
          model = "auto";
        };
      };
    };
  };

  windsurfSettings = {
    "workbench.colorTheme" = "Tokyo Night";
    "git.autofetch" = true;
    "git.confirmSync" = false;
  };

  vscodeKeybindings = [
    {
      key = "ctrl+alt+h";
      command = "extension.copyMarkdownAsHtml";
    }
  ];

  cursorKeybindings = [
    {
      key = "ctrl+i";
      command = "aichat.newchataction";
    }
    {
      key = "ctrl+l";
      command = "expandLineSelection";
      when = "editorTextFocus";
    }
    {
      key = "ctrl+l";
      command = "-aichat.newchataction";
    }
  ];

  syncScript = pkgs.writeShellApplication {
    name = "galleria-sync-editor-config";
    runtimeInputs = [ pkgs.jsonc-merge ];
    text = ''
      xdg_config="''${XDG_CONFIG_HOME:-$HOME/.config}"

      jsonc-merge \
        "$xdg_config/Code/User/settings.json" '${builtins.toJSON vscodeSettings}' \
        "$xdg_config/Cursor/User/settings.json" '${builtins.toJSON cursorSettings}' \
        "$xdg_config/zed/settings.json" '${builtins.toJSON zedSettings}' \
        "$xdg_config/Windsurf/User/settings.json" '${builtins.toJSON windsurfSettings}'

      # Keybindings: seeded only when absent, never overwritten.
      seed_keybindings() {
        local file="$1"
        local content="$2"
        if [[ ! -e "$file" ]]; then
          mkdir -p "$(dirname "$file")"
          printf '%s\n' "$content" >"$file"
        fi
      }

      seed_keybindings \
        "$xdg_config/Code/User/keybindings.json" \
        '${builtins.toJSON vscodeKeybindings}'
      seed_keybindings \
        "$xdg_config/Cursor/User/keybindings.json" \
        '${builtins.toJSON cursorKeybindings}'
    '';
  };

  # Extensions installed on the Windows source machine
  # (`code --list-extensions` / `cursor --list-extensions`).
  vscodeExtensions = [
    "astro-build.astro-vscode"
    "cweijan.vscode-office"
    "donjayamanne.githistory"
    "eamodio.gitlens"
    "github.codespaces"
    "github.remotehub"
    "github.vscode-pull-request-github"
    "jerriepelser.copy-markdown-as-html"
    "mgmcdermott.vscode-language-babel"
    "mhutchie.git-graph"
    "ms-ceintl.vscode-language-pack-ja"
    "ms-python.debugpy"
    "ms-python.python"
    "ms-python.vscode-pylance"
    "ms-python.vscode-python-envs"
    "ms-vscode-remote.remote-ssh"
    "ms-vscode-remote.remote-ssh-edit"
    "ms-vscode-remote.remote-wsl"
    "ms-vscode.cmake-tools"
    "ms-vscode.cpp-devtools"
    "ms-vscode.cpptools"
    "ms-vscode.cpptools-extension-pack"
    "ms-vscode.cpptools-themes"
    "ms-vscode.hexeditor"
    "ms-vscode.js-debug-nightly"
    "ms-vscode.remote-explorer"
    "ms-vscode.remote-repositories"
    "ms-vscode.remote-server"
    "ms-vscode.vscode-typescript-next"
    "myriad-dreamin.tinymist"
    "nako3vscode.nako3-vscode"
    "shd101wyy.markdown-preview-enhanced"
    "suhaibbinyounis.github-copilot-api-vscode"
    "taizod1024.ac-ts-extension"
    "twxs.cmake"
    "xabikos.javascriptsnippets"
    "xuangeaha.just-print-it"
    "yzane.markdown-pdf"
    "yzhang.markdown-all-in-one"
  ];

  cursorExtensions = [
    "anysphere.cursorpyright"
    "anysphere.remote-containers"
    "anysphere.remote-ssh"
    "anysphere.remote-wsl"
    "astro-build.astro-vscode"
    "cweijan.vscode-office"
    "davidanson.vscode-markdownlint"
    "donjayamanne.githistory"
    "dwtexe.cursor-stats"
    "github.codespaces"
    "github.vscode-pull-request-github"
    "ing-bank.vscode-psl"
    "jerriepelser.copy-markdown-as-html"
    "lyuwenhan.code-formatter-and-minifier"
    "mgmcdermott.vscode-language-babel"
    "mhutchie.git-graph"
    "ms-ceintl.vscode-language-pack-ja"
    "ms-python.debugpy"
    "ms-python.python"
    "ms-vscode.cmake-tools"
    "ms-vscode.cpptools"
    "ms-vscode.cpptools-extension-pack"
    "ms-vscode.cpptools-themes"
    "ms-vscode.hexeditor"
    "ms-vscode.js-debug-nightly"
    "ms-vscode.vscode-typescript-next"
    "myriad-dreamin.tinymist"
    "randomfractalsinc.vscode-data-preview"
    "redhat.java"
    "rickaym.manim-sideview"
    "taizod1024.ac-ts-extension"
    "twxs.cmake"
    "vscjava.vscode-gradle"
    "vscjava.vscode-java-debug"
    "vscjava.vscode-java-dependency"
    "vscjava.vscode-java-pack"
    "vscjava.vscode-java-test"
    "vscjava.vscode-maven"
    "xabikos.javascriptsnippets"
    "yzane.markdown-pdf"
    "yzhang.markdown-all-in-one"
  ];

  installEditorExtensions = pkgs.writeShellApplication {
    name = "galleria-install-editor-extensions";
    runtimeInputs = [
      pkgs.vscode
      pkgs.code-cursor
    ];
    text = ''
      usage() {
        echo "Usage: galleria-install-editor-extensions [vscode|cursor|all]" >&2
        exit 2
      }

      install_with() {
        local cli="$1"
        shift
        if ! command -v "$cli" >/dev/null 2>&1; then
          echo "galleria-install-editor-extensions: '$cli' not on PATH, skipped" >&2
          return 0
        fi
        local ext
        for ext in "$@"; do
          echo "Installing $ext with $cli ..."
          "$cli" --install-extension "$ext" ||
            echo "warning: failed to install $ext" >&2
        done
      }

      vscode_extensions=(${lib.concatMapStringsSep " " lib.escapeShellArg vscodeExtensions})
      cursor_extensions=(${lib.concatMapStringsSep " " lib.escapeShellArg cursorExtensions})

      case "''${1:-all}" in
        vscode)
          install_with code "''${vscode_extensions[@]}"
          ;;
        cursor)
          install_with cursor "''${cursor_extensions[@]}"
          ;;
        all)
          install_with code "''${vscode_extensions[@]}"
          install_with cursor "''${cursor_extensions[@]}"
          ;;
        *)
          usage
          ;;
      esac
    '';
  };
in
lib.mkIf (flakeTarget == "galleria") {
  home.packages =
    with pkgs;
    [
      # Python / Rust / Go / JS toolchains.
      python313
      uv
      poetry
      pipx
      manim
      rustup
      go
      bun
      deno

      # .NET / Java (combinePackages merges both SDKs under one /bin/dotnet).
      (dotnetCorePackages.combinePackages [
        dotnet-sdk_9
        dotnet-sdk_10
      ])
      jdk25
      maven

      # Native build/debug.
      gcc
      cmake
      ninja
      pkg-config
      gdb

      # Hardware / game / mobile.
      kicad
      android-studio
      unityhub

      # Editors (Cursor, Zed, Neovim, Antigravity are in programs.nix).
      vscode
      devin-desktop

      # DB / security.
      burpsuite
      sqlitebrowser
      letos
      sqlite

      # CLI utilities (jq is already in programs.nix; poppler/tesseract power the imozuru skill).
      pandoc
      imagemagick
      streamlink
      poppler-utils
      (tesseract.override {
        enableLanguages = [
          "eng"
          "jpn"
        ];
      })
      openssl
      yq-go
      git-filter-repo
      fzf
      eza
      zoxide
      lazygit
      delta
      ncdu
    ]
    ++ [ installEditorExtensions ];

  programs.git = {
    lfs.enable = true;
    settings.pull.rebase = true;
  };

  # programs.nix already enables gh with git_protocol=https; this only
  # adds the `gh co` alias.
  programs.gh.settings.aliases.co = "pr checkout";

  programs.ssh = {
    enable = true;
    # The pinned Home Manager defaults `enableDefaultConfig` to true and
    # warns; disable it and declare an explicit "*" defaults block alongside
    # the host aliases below.
    enableDefaultConfig = false;
    settings = {
      "*" = {
        AddKeysToAgent = "yes";
        ServerAliveInterval = 60;
        ServerAliveCountMax = 3;
        HashKnownHosts = "yes";
      };
      MiraiServer = {
        HostName = "133.242.235.212";
        User = "shimesaba";
        Port = 22;
      };
      RaspberryPi = {
        HostName = "100.71.240.112";
        User = "shimesaba";
        Port = 22;
      };
      "153.126.151.179" = {
        HostName = "153.126.151.179";
        User = "kosenD7GNP";
      };
      "192.168.1.50" = {
        HostName = "192.168.1.50";
        User = "mitac";
        Port = 22;
      };
    };
  };

  home.sessionVariables = {
    JAVA_HOME = "${pkgs.jdk25}";
    MAVEN_HOME = "${pkgs.maven}";
    RUSTUP_HOME = "${config.xdg.dataHome}/rustup";
    CARGO_HOME = "${config.xdg.dataHome}/cargo";
    UV_CACHE_DIR = "${config.xdg.cacheHome}/uv";
    UV_PYTHON_PREFERENCE = "managed";
    TYPST_FONT_PATHS = "/run/current-system/sw/share/X11/fonts:/etc/profiles/per-user/mitac/share/fonts:${config.home.homeDirectory}/.local/share/fonts";
  };

  # Ported verbatim from Windows `%APPDATA%\Zed\AGENTS.md`.
  xdg.configFile."zed/AGENTS.md".text = ''
    ## Commit message

    You are an expert at writing Git commits. Your job is to write a short clear commit message that summarizes the changes.

    If you can accurately express the change in just the subject line, don't include anything in the message body. Only use the body when it is providing *useful* information.

    Don't repeat information from the subject line in the message body.

    Only return the commit message in your response. Do not include any additional meta-commentary about the task. Do not include the raw diff output in the commit message.

    Follow good Git style:

    - Separate the subject from the body with a blank line
    - Try to limit the subject line to 50 characters
    - Capitalize the subject line
    - Do not end the subject line with any punctuation
    - Use the imperative mood in the subject line
    - Wrap the body at 72 characters
    - Keep the body short and concise (omit it entirely if not useful)
  '';

  home.activation.syncGalleriaEditorConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${syncScript}/bin/galleria-sync-editor-config || true
  '';
}
