-- Typst editing overrides on top of lazyvim.plugins.extras.lang.typst.
-- Matches Cursor's Tinymist settings in modules/home/agents/cursor.nix:
--   - Auto-format on save via typstyle (LazyVim default + conform)
--   - Auto-export PDF on save (exportPdf = "onSave")
--   - System fonts enabled (systemFonts = true)
--   - Live browser preview via typst-preview.nvim (<leader>cp)
return {
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        tinymist = {
          keys = {
            {
              "<leader>ce",
              "<cmd>LspTinymistExportPdf<cr>",
              ft = "typst",
              desc = "Export Typst to PDF",
            },
          },
          settings = {
            formatterMode = "typstyle",
            exportPdf = "onSave",
            systemFonts = true,
          },
        },
      },
    },
  },
}
