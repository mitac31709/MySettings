{
  description = "NixOS configuration for mitac (Hyprland (UWSM) + greetd, Chromebook delbin & VAIO)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Declarative age-encrypted secrets (decrypted at activation using Bitwarden-backed master key).
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Live systemd job tree on the boot console.
    # https://codeberg.org/wvhulle/bootvine/src/branch/main/docs/install.md
    bootvine = {
      url = "git+https://codeberg.org/wvhulle/bootvine";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # ChromeOS ALSA UCM overlays (sof-rt5682 etc. for volteer/delbin)
    alsa-ucm-conf-cros = {
      url = "github:WeirdTreeThing/alsa-ucm-conf-cros/standalone";
      flake = false;
    };
    # Declarative AI agent skills & plugins (updated by `flake-update`).
    ponytail = {
      url = "github:DietrichGebert/ponytail";
      flake = false;
    };
    gemini-desktop-commander-mcp = {
      url = "github:kuraneko1/gemini-desktop-commander-mcp";
      flake = false;
    };
    agent-desktop-skills = {
      url = "github:vercel-labs/agent-desktop";
      flake = false;
    };
    jakubkrehel-skills = {
      url = "github:jakubkrehel/skills";
      flake = false;
    };
    # Hermes Agent (CLI + ACP). Do not follow nixpkgs — uv2nix lock pins upstream.
    hermes-agent.url = "github:NousResearch/hermes-agent";
    # Colorshell (GTK4 + Astal Hyprland desktop shell). Do not follow nixpkgs —
    # our 26.11 nixpkgs removed pkgs.astal, while colorshell pins a compatible nixpkgs + pywal16.
    colorshell = {
      url = "github:retrozinndev/colorshell";
      inputs.home-manager.follows = "home-manager";
    };
    # Hyprshell v4.11.0-alpha.2 (live window previews in Alt+Tab switcher; nixpkgs ships 4.10.9).
    hyprshell = {
      url = "github:H3rmt/hyprshell/v4.11.0-alpha.2";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
      # Same flake-parts as bootvine (eval-time library only; one copy to fetch).
      inputs.flake-parts.follows = "bootvine/flake-parts";
    };
    # Vendor .debs (flake update re-fetches; see scripts/flake-update.sh).
    # Keep URL version in sync with uniclipboardVersion below (flake-update.sh).
    uniclipboard-deb = {
      url = "https://github.com/UniClipboard/UniClipboard/releases/download/desktop/v2.4.0-build.6/uniclipboard-2.4.0-build.6-linux-amd64.deb";
      flake = false;
    };
    # Keep URL version in sync with grokBotVersion below (flake-update.sh).
    grok-bot-deb = {
      url = "https://downloads.cursor.com/grokbot/stable/01cdb5240ce35b5568f47d850ee95710c93903cf/linux/x64/grok-bot_1.11.0_amd64.deb";
      flake = false;
    };
    # Keep URL version in sync with orcaIdeVersion below (flake-update.sh).
    orca-ide-deb = {
      url = "https://github.com/stablyai/orca/releases/download/v1.4.304/orca-ide_1.4.304_amd64.deb";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      agenix,
      bootvine,
      ...
    }@inputs:
    let
      system = "x86_64-linux";
      # Must match inputs.uniclipboard-deb URL (updated by scripts/flake-update.sh).
      uniclipboardVersion = "2.4.0-build.6";
      # Must match inputs.grok-bot-deb URL (updated by scripts/flake-update.sh).
      grokBotVersion = "1.11.0";
      # Must match inputs.orca-ide-deb URL (updated by scripts/flake-update.sh).
      orcaIdeVersion = "1.4.304";

      overlay = import ./overlays {
        inherit
          inputs
          uniclipboardVersion
          grokBotVersion
          orcaIdeVersion
          ;
      };

      # One NixOS system per directory under hosts/. Adding a desktop host is
      # just adding hosts/<name>/ (see modules/nixos/profiles/workstation.nix).
      mkHost =
        flakeTarget:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit inputs flakeTarget; };
          modules = [
            ./hosts/${flakeTarget}
            home-manager.nixosModules.home-manager
            agenix.nixosModules.default
            bootvine.nixosModules.default
            {
              # Links this generation to a git commit (shows in
              # `nixos-rebuild list-generations` / `nixos-version --json`).
              # Uncommitted trees get dirtyRev / dirtyShortRev; clean trees get rev.
              system.configurationRevision = self.rev or self.dirtyRev or "dirty";

              # Identity of the checkout this generation was built from. Unlike
              # configurationRevision (a commit), narHash also captures the
              # contents of a dirty worktree, so `my-settings-status` can tell
              # exactly whether the running system matches the live checkout.
              environment.etc."mySettings/build.json".text = builtins.toJSON {
                narHash = self.narHash or "unknown";
                revision = self.rev or self.dirtyRev or "unknown";
                shortRevision = self.shortRev or self.dirtyShortRev or "unknown";
              };

              nixpkgs.config.allowUnfree = true;
              nixpkgs.overlays = [ overlay ];
              home-manager = {
                useGlobalPkgs = true;
                useUserPackages = true;
                # Rename colliding existing files instead of failing activation
                # (e.g. ~/.config/user-dirs.dirs from xdg-user-dirs).
                backupFileExtension = "backup";
                extraSpecialArgs = { inherit inputs flakeTarget; };
                users.mitac = import ./modules/home/default.nix;
              };
            }
          ];
        };

      hostNames = builtins.attrNames (
        nixpkgs.lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./hosts)
      );
      hosts = nixpkgs.lib.genAttrs hostNames mkHost;
    in
    {
      nixosConfigurations = hosts // {
        # Legacy alias so existing `.#mitac` rebuild commands keep working.
        mitac = hosts.chromebook;
      };

      overlays.default = overlay;

      # `nix fmt` formats every .nix file with the official formatter.
      formatter.${system} = nixpkgs.legacyPackages.${system}.nixfmt;

      packages.${system} = {
        # Colorshell's T3 status bridge. Same sources the hosts install.
        agent-run-status =
          let
            pkgs = import nixpkgs {
              inherit system;
              config.allowUnfree = true;
            };
          in
          pkgs.callPackage ./pkgs/agent-run-status { };
      };
    };
}
