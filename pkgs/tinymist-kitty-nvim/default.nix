# Live Typst preview rendered directly inside a Neovim split via the
# Kitty graphics protocol + Unicode placeholders (verified on Ghostty 1.3+).
# Builds the Rust `typst-term-preview` server binary and installs the Lua
# plugin files (`lua/`, `plugin/`) in the same output so it can be used both
# in `programs.neovim.extraPackages` and in `lazy-plugins.nix`.
{
  lib,
  rustPlatform,
  fetchFromGitHub,
}:

rustPlatform.buildRustPackage rec {
  pname = "tinymist-kitty-nvim";
  version = "0.1.0-unstable-2026-06-12";

  src = fetchFromGitHub {
    owner = "Y-jiji";
    repo = "tinymist-kitty.nvim";
    rev = "ac6dc76e2165732603a45373cefed5d647bd6794";
    hash = "sha256-MRcKcbRfvGSX2qATuBf+mPtWj4TJZzacQKivmHlokt4=";
  };

  cargoLock = {
    lockFile = "${src}/Cargo.lock";
    outputHashes = {
      "tinymist-derive-0.14.6" = "sha256-59ZdLez0+x/QaUTs+693yCMJXVT+y70KYDhhpIIZwBY=";
      "typst-0.14.2" = "sha256-NNGY2EuQ2seX4Dy6dS21AvLcnnOqEF5T+9QRHyXVAc4=";
      "reflexo-0.7.0-rc2" = "sha256-C2cUzPgnwB0u+7EvpRYjXlAGjm/ENN/mKa9gS3SJY1Q=";
    };
  };

  cargoBuildFlags = [
    "--bin"
    "typst-term-preview"
  ];

  # Integration tests expect an interactive TTY / Kitty terminal.
  doCheck = false;

  postInstall = ''
    cp -r lua plugin "$out/"
  '';

  meta = {
    description = "Live Typst preview rendered into Neovim via Kitty graphics protocol";
    homepage = "https://github.com/Y-jiji/tinymist-kitty.nvim";
    platforms = lib.platforms.linux;
    mainProgram = "typst-term-preview";
  };
}
