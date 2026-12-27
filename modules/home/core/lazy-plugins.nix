# LazyVim's core specs, built from nixpkgs instead of cloned at nvim startup.
# Directory names are lazy.nvim's plugin.name (the repo, or the spec's `name`).
# Treesitter parsers are a separate runtime dir: nvim-treesitter main looks in
# `install_dir/parser`, not in the plugin tree. See modules/home/core/nvim/lua/plugins/nix.lua.
{ pkgs, lib }:
let
  tinymistKitty = pkgs.callPackage ../../../pkgs/tinymist-kitty-nvim { };

  # Patch the Lua layer without rebuilding the Rust server binary:
  #   1. Use vim.api.nvim_ui_send on Neovim 0.12+/0.13 (io.write does not reach
  #      the remote TUI process, so Kitty graphics never render).
  #   2. Extend socket connect retries from 2.1s to 15s (cold system font scan
  #      in typst-term-preview takes ~3s).
  #   3. Auto-detect project root (typst.toml / .git) so `/template.typ`
  #      imports work when opening files from subdirectories.
  #   4. Reset cached layout/placement state on close so toggling back on
  #      always re-renders.
  tinymistKittyPlugin = pkgs.runCommand "tinymist-kitty-nvim-lua" { } ''
    mkdir -p "$out"
    cp -r "${tinymistKitty}/lua" "${tinymistKitty}/plugin" "$out/"
    chmod -R u+w "$out"

    substituteInPlace "$out/lua/typst_term_preview/window.lua" \
      --replace-fail \
        $'  io.write(bytes)\n  io.flush()' \
        $'  if vim.api.nvim_ui_send then\n    vim.api.nvim_ui_send(bytes)\n  else\n    io.write(bytes)\n    io.flush()\n  end' \
      --replace-fail \
        $'  M._highlight_image_id = nil\nend' \
        $'  M._highlight_image_id = nil\n  M._last_geom_hash = nil\n  M._last_hl_hash = nil\n  M._last_placement = {}\nend'

    substituteInPlace "$out/lua/typst_term_preview/server.lua" \
      --replace-fail \
        'connect_with_retry(socket_path, 10, 200, on_ready)' \
        'connect_with_retry(socket_path, 60, 250, on_ready)'

    substituteInPlace "$out/lua/typst_term_preview/init.lua" \
      --replace-fail \
        'local root = opts.root or vim.fn.getcwd()' \
        $'local function detect_root(p)\n    local env_root = os.getenv("TYPST_ROOT")\n    if env_root and env_root ~= "" then return env_root end\n    local dir = vim.fs.dirname(p)\n    local found = vim.fs.find({ "typst.toml", ".git" }, { path = dir, upward = true })\n    if #found > 0 then return vim.fs.dirname(found[1]) end\n    return vim.fn.getcwd()\n  end\n  local root = opts.root or detect_root(path)'
  '';

  plugins = {
    "LazyVim" = pkgs.vimPlugins.LazyVim;
    "lazy.nvim" = pkgs.vimPlugins.lazy-nvim;
    "lazydev.nvim" = pkgs.vimPlugins.lazydev-nvim;
    "ts-comments.nvim" = pkgs.vimPlugins.ts-comments-nvim;
    "mini.ai" = pkgs.vimPlugins.mini-ai;
    "mini.pairs" = pkgs.vimPlugins.mini-pairs;
    "mini.icons" = pkgs.vimPlugins.mini-icons;
    "bufferline.nvim" = pkgs.vimPlugins.bufferline-nvim;
    # spec sets `name = "catppuccin"` (the repo name is just "nvim").
    "catppuccin" = pkgs.vimPlugins.catppuccin-nvim;
    "tokyonight.nvim" = pkgs.vimPlugins.tokyonight-nvim;
    "flash.nvim" = pkgs.vimPlugins.flash-nvim;
    "todo-comments.nvim" = pkgs.vimPlugins.todo-comments-nvim;
    "trouble.nvim" = pkgs.vimPlugins.trouble-nvim;
    "which-key.nvim" = pkgs.vimPlugins.which-key-nvim;
    "gitsigns.nvim" = pkgs.vimPlugins.gitsigns-nvim;
    "grug-far.nvim" = pkgs.vimPlugins.grug-far-nvim;
    "conform.nvim" = pkgs.vimPlugins.conform-nvim;
    "snacks.nvim" = pkgs.vimPlugins.snacks-nvim;
    "nvim-lint" = pkgs.vimPlugins.nvim-lint;
    # mason*.nvim is disabled in lua/plugins/nix.lua (dev = false) and is not
    # linked here. LSP binaries are programs.neovim.extraPackages.
    "nvim-lspconfig" = pkgs.vimPlugins.nvim-lspconfig;
    "nvim-treesitter" = pkgs.vimPlugins.nvim-treesitter;
    "nvim-treesitter-textobjects" = pkgs.vimPlugins.nvim-treesitter-textobjects;
    "nvim-ts-autotag" = pkgs.vimPlugins.nvim-ts-autotag;
    "noice.nvim" = pkgs.vimPlugins.noice-nvim;
    "nui.nvim" = pkgs.vimPlugins.nui-nvim;
    "lualine.nvim" = pkgs.vimPlugins.lualine-nvim;
    "persistence.nvim" = pkgs.vimPlugins.persistence-nvim;
    "plenary.nvim" = pkgs.vimPlugins.plenary-nvim;
    "typst-preview.nvim" = pkgs.vimPlugins.typst-preview-nvim;
    "tinymist-kitty.nvim" = tinymistKittyPlugin;
  };

  # LazyVim's default ensure_installed, plus nix and typst (this repo's docs).
  # Queries stay inside the nvim-treesitter plugin; this dir is parser/*.so.
  treesitterGrammars = pkgs.vimPlugins.nvim-treesitter.withPlugins (p: [
    p.bash
    p.c
    p.diff
    p.html
    p.javascript
    p.jsdoc
    p.json
    p.lua
    p.luadoc
    p.luap
    p.markdown
    p.markdown_inline
    p.nix
    p.printf
    p.python
    p.query
    p.regex
    p.toml
    p.tsx
    p.typescript
    p.typst
    p.vim
    p.vimdoc
    p.xml
    p.yaml
  ]);
in
{
  plugins = pkgs.linkFarm "lazyvim-plugins" (
    lib.mapAttrsToList (name: path: {
      inherit name path;
    }) plugins
  );
  treesitter = pkgs.symlinkJoin {
    name = "nvim-treesitter-parsers";
    paths = treesitterGrammars.dependencies;
  };
  inherit tinymistKitty;
}
