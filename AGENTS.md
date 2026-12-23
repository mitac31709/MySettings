# AGENTS.md

## What this repo is

NixOS monorepo for `mitac` with **two flakes** (see `docs/architecture.md`):
- Root `flake.nix`: desktop hosts — `.#chromebook` (ASUS CX5500FE "delbin") and `.#vaio` (Intel 8th+ gen); `.#mitac` is a legacy alias of chromebook. greetd/tuigreet + Hyprland (UWSM, default) & optional COSMIC desktop + Home Manager.
- `servers/flake.nix`: headless servers — `servers#gmktek` and `servers#raspberrypi` (separate nixpkgs pins and 14d GC in `servers/modules/common.nix`; rebuild on host via `sudo nixos-rebuild switch --flake /home/mitac/MySettings/servers#<host>`).

Not an app/server: "running" it means nix eval/build. Real desktop application is `sudo nixos-rebuild switch --flake .#chromebook|.#vaio` on the target machine (see `README.md`). No CI, no test suite, no `opencode.json`.

## Design principles (North Star)

- **Declarative & single source of truth**: Keep all OS, service, and user config declarative in this repo. Avoid imperative installs (`npm -g`, `uv tool install`, manual edits) and avoid duplicating definitions across modules/flakes.
- **Keep the system fast and lean**: Before adding a resident `systemd` service/timer or `home.activation` hook, check whether on-demand activation, existing features, or ephemeral `nix run` suffices. Gate optional heavy features behind `mitac.features.*` / `mitac.server.features.*`.
- **Leave no drift or leftovers**: When removing or refactoring a feature, clean up dead references, unused packages, and leftover state/caches instead of letting them accumulate.

Nix is on PATH and the daemon normally runs. If a `nix` command errors with `cannot connect to socket at '/nix/var/nix/daemon-socket/socket'`, start `nix-daemon` in the background and retry.

## Commands you'd otherwise guess wrong

- Fast sanity eval (all modules load): `nix eval .#nixosConfigurations.chromebook.config.networking.hostName` (same for `vaio`; servers: `nix eval ./servers#nixosConfigurations.gmktek.config.networking.hostName` / `raspberrypi`).
- **Never** `nix eval ...options...` (especially `options.home-manager.users`) — forces the whole options tree and stalls the machine. Use narrow `config.` paths or `rg` the module sources. If unavoidable, eval a leaf under `nice -n 19 ionice -c3` (interactive helper: `nix-eval-low`).
- Build a declared package: `nix build .#nixosConfigurations.vaio.config.home-manager.users.mitac.programs.neovim.finalPackage`.
- Full checks (only when `hardware-configuration.nix` matches the target): `nix flake check`, `nix build .#nixosConfigurations.<host>.config.system.build.toplevel`.
- Format: `nix fmt` (nixfmt RFC style; `nix run nixpkgs#nixfmt -- --check $(git ls-files '*.nix')` to check only).
- Refactor safety net: `scripts/eval-hosts.sh` prints every host's toplevel `.drv` without building; compare before/after (same `.drv` = same system). Layout and how to add hosts/features: `docs/architecture.md`.
- Don't run a full `nix build` just to "verify" a finished config change — the user's `rebuild` does that.

## Non-obvious wiring

- `rebuild`, `generations`, `secrets`, `flake-update` are **Nix-store wrapper commands** defined in `modules/home/core/shell.nix` / `modules/home/core/flake-tools.nix`, not the files in `scripts/`. Editing `scripts/` changes nothing until `rebuild`.
- They act on `repoPath` from `lib/machine.nix` (default `/home/mitac/MySettings`, overridable via `mitac.repoPath`). The `rebuild` target comes from `flakeTarget` / `mitac.flakeHost` (fallback `chromebook`); `rebuild vaio` overrides it. After this config is applied, `rebuild` runs `nh os switch <repoPath> -H <host>` (and `-- --impure` when the Hiragino OTF directory exists).
- `flake-update` runs `nix flake update` (all inputs) **and** rewrites pinned `.deb` URLs + custom package versions in `flake.nix` / `pkgs/` (UniClipboard / Grok Bot / Orca IDE / Meltype / Antigravity / wol-pc / ibis-office / helium). Don't substitute a bare `nix flake update` — it skips the version sync.
- `my-settings-auto-upgrade.timer` (gated by `mitac.features.autoUpgrade`) runs `flake-update` as `mitac`, auto-commits clean updates locally (no push), and runs `nixos-rebuild boot` on AC power (reverting the auto-commit if the build fails).
- Home Manager sets `backupFileExtension = "backup"` — colliding files are renamed instead of failing activation.

## Gotchas

- `hosts/vaio/hardware-configuration.nix` is a `lib.mkDefault` placeholder; regenerate on the target machine before switching. `hosts/chromebook/hardware-configuration.nix` is the real delbin config.
- Chromebook ALSA UCM merge (`modules/nixos/hardware/chromebook/audio.nix`) copies from read-only `/nix/store` inputs with `cp -a --no-preserve=mode` so the tree stays writable.
- Graphify is optional: `nix run nixpkgs#uv -- tool install graphifyy`, then `export PATH="$HOME/.local/bin:$PATH"`; `graphify update .` after structural edits (`graphify-out/` is gitignored). Use it for architecture/refactor questions, not as a prelude to every read.

## Workflow / rules

- Work and commit only on `main`; never develop on the `chromebook` branch.
- OpenCode does **not** auto-load `.cursor/rules/*.mdc`. At the start of work, read every `alwaysApply: true` rule (plus glob-scoped ones when editing matching files). The ones that change behavior most:
  - `generation-tags` — bump `system.nixos.tags` in `modules/nixos/core/release.nix` on meaningful config changes (skip docs/rules/cheatsheet-only edits; no `gen/NN-*` tags).
  - `commit-before-next-unit` / `committing-changes-with-git` — commit finished verified units; git safety (no force-push, no `--no-verify`, no config edits, HEREDOC commit messages, ask before push).
  - `nix-eval-avoid-options` — see above.
  - `cheatsheet-expand` — for reusable answers, also update `modules/home/desktop/cheatsheet-data.nix` (imported by `hyprland.nix` as `cheatsheetEntries`).
  - `backup-staging` — prefer declarative Nix/agenix (`secrets/*.age`); only machine-specific non-secret state goes in `modules/nixos/core/backup.nix` (`systemStagingSources`), with `scripts/restore-on-nixos.sh` + `README.md` updated too.
  - `declarative-agent-skills` — manage AI agent skills/plugins declaratively via `flake.nix` (`flake = false` inputs) + `modules/home/agents/agent-skills.nix` instead of imperative-only installs.
  - `evaluate-existing-tools` — before building a new app/tool/script, check whether an existing tool already does the job; if so, use it instead of writing your own.
  - `avoid-premature-workarounds`, `investigate-before-conclude`, `prefer-native-tools`, `communication-style`, `skip-build-on-completion` — investigate root causes, read logs before concluding, prefer native CLI over ad-hoc Python, answer concisely.
