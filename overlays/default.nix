# Package overlay shared by every desktop host: local packages under pkgs/,
# vendor .debs pinned in flake.nix, and a few nixpkgs overrides.
# Versions for the .deb inputs stay in flake.nix (scripts/flake-update.sh edits them there).
{
  inputs,
  uniclipboardVersion,
  grokBotVersion,
  orcaIdeVersion,
}:

final: prev: {
  # Cursor (GUI + Agent CLI) comes from the same nixpkgs as the rest of the system.
  # Cursor's resources/helpers/node is an unpatched FHS binary that
  # SIGSEGVs under nix-ld on this host (dl_main / SEGV_ACCERR). MCP
  # / npm-exec helpers then dump core. Point it at nixpkgs node.
  code-cursor = prev.code-cursor.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      helperNode="$out/lib/cursor/resources/app/resources/helpers/node"
      if [[ -e "$helperNode" ]]; then
        rm -f "$helperNode"
        ln -s ${final.nodejs}/bin/node "$helperNode"
      fi
    '';
  });
  uniclipboard = final.callPackage ../pkgs/uniclipboard {
    src = inputs.uniclipboard-deb;
    version = uniclipboardVersion;
  };
  # Meltype Linux preview as Fcitx5 addon (not in nixpkgs).
  meltype = final.callPackage ../pkgs/meltype { };
  # Official Grok Bot Linux desktop (Cursor / x.ai).
  grok-bot = final.callPackage ../pkgs/grok-bot {
    src = inputs.grok-bot-deb;
    version = grokBotVersion;
  };
  # Orca IDE: parallel agentic development desktop app (stablyai/orca).
  orca-ide = final.callPackage ../pkgs/orca-ide {
    src = inputs.orca-ide-deb;
    version = orcaIdeVersion;
  };
  # 1.8.4 + Hyprland/XWayland AWT / sounds / no-update-prompt wrapper.
  jquake = final.callPackage ../pkgs/jquake { inherit (prev) jquake; };
  # Google Antigravity CLI (`agy`; binary from antigravity-public).
  antigravity = final.callPackage ../pkgs/antigravity { };
  # Official Node.js 22.19.0 binary for DeepSeek Harness (`node-addon-require-builtin`).
  nodejs-official = final.callPackage ../pkgs/nodejs-official { };
  # Honor -no-imdkit and -password on Wayland text-input-v3 so
  # password prompts bypass Fcitx5/Meltype (upstream PR #2372).
  rofi-unwrapped = prev.rofi-unwrapped.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      ../pkgs/rofi-prompt/rofi-wayland-no-imdkit.patch
    ];
  });
  # Unified Rofi prompt helpers (Askpass, Pinentry, Polkit).
  rofi-prompt = final.callPackage ../pkgs/rofi-prompt { };
  # Wake-on-LAN SSH relay client (`wake-pc`) & desktop entry.
  wol-pc = final.callPackage ../pkgs/wol-pc { };
  # Atomic JSONC/JSON deep-merge helper for writable app configs.
  jsonc-merge = final.callPackage ../pkgs/jsonc-merge { };
  # Flake lock + watched nixpkgs package update checker.
  flake-update-check-flake = final.callPackage ../pkgs/flake-update-check-flake { };
  # Chromebook USB-C power-role policy via Cros EC ioctl.
  chromebook-typec-prefer-sink = final.callPackage ../pkgs/chromebook-typec-prefer-sink { };
  # Power-button + keyd evdev chord watcher.
  power-chords = final.callPackage ../pkgs/power-chords { };
  # User-space power-save mode CLI and battery/AC auto-switch watcher.
  power-save = final.callPackage ../pkgs/power-save { };
  # NetworkManager agenix profile deploy/sync/import helper.
  nm-agenix = final.callPackage ../pkgs/nm-agenix { };
  # Vivaldi Web Store extension tree repair CLI.
  vivaldi-extensions-repair = final.callPackage ../pkgs/vivaldi-extensions-repair { };
  # On-demand llama.cpp server manager, CLI, and T3 Code ACP stdio server.
  local-llm = final.callPackage ../pkgs/local-llm { };
  # On-demand Google Colab Inkling 2 Mini OpenAI-compatible proxy and CLI.
  colab-inkling = final.callPackage ../pkgs/colab-inkling { };
  # API-based povo Data Oasis and data management client (local Web UI + CLI).
  povo-oasis = final.callPackage ../pkgs/povo-oasis { };
  # Native Go helper for restore-on-nixos tree moves, CRX extract, and scrubbing.
  restore-helper = final.callPackage ../pkgs/restore-helper { };
  # Activity trackers: WhatPulse and Screenpipe.
  whatpulse = final.callPackage ../pkgs/whatpulse { };
  screenpipe = final.callPackage ../pkgs/screenpipe { };
  # Cursor Gothic sans-serif typeface (OpenType extracted from WOFF2).
  cursor-gothic = final.callPackage ../pkgs/cursor-gothic { };
  # T3 Code 0.1.11 (nixpkgs still ships 0.1.8) + Antigravity 1.5 quota auto-resume patch.
  t3code = final.callPackage ../pkgs/t3code { };
  # Tilion Fortress: local stealth Chromium engine + tilion / tilion-mcp CLI.
  tilion-fortress = final.callPackage ../pkgs/tilion-fortress { };
  # ibisOffice: GPU-accelerated office suite (DOCX/XLSX/PPTX) from official Linux AppImage.
  ibis-office = final.callPackage ../pkgs/ibis-office { };
  # Helium: privacy-first Chromium-based web browser (imputnet/helium).
  helium = final.callPackage ../pkgs/helium { };
  # Hyprshell v4.11.0-alpha.2 for live window previews (nixpkgs ships 4.10.9).
  hyprshell = inputs.hyprshell.packages.${prev.stdenv.hostPlatform.system}.hyprshell;
  # Workaround for nixpkgs#593243: nixos/virtualbox-host.nix passes `virtualbox`
  # to `boot.kernelPackages.virtualbox.override`, while pkgs/os-specific/linux/virtualbox
  # expects `virtualboxHardened` (fixed on nixpkgs master, pending nixos-unstable).
  # Apply to both `linuxPackages` (chromebook/vaio) and `linuxPackages_latest` (galleria).
  linuxPackages = prev.linuxPackages.extend (
    _kfinal: kprev: {
      virtualbox = kprev.virtualbox // {
        override =
          args:
          kprev.virtualbox.override (
            if args ? virtualbox && !(args ? virtualboxHardened) then
              (builtins.removeAttrs args [ "virtualbox" ])
              // {
                virtualboxHardened = args.virtualbox;
              }
            else
              args
          );
      };
    }
  );
  linuxPackages_latest = prev.linuxPackages_latest.extend (
    _kfinal: kprev: {
      virtualbox = kprev.virtualbox // {
        override =
          args:
          kprev.virtualbox.override (
            if args ? virtualbox && !(args ? virtualboxHardened) then
              (builtins.removeAttrs args [ "virtualbox" ])
              // {
                virtualboxHardened = args.virtualbox;
              }
            else
              args
          );
      };
    }
  );
}
