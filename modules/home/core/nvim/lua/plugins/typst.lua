-- Typst editing overrides on top of lazyvim.plugins.extras.lang.typst.
-- Matches Cursor's Tinymist settings in modules/home/agents/cursor.nix:
--   - Auto-format on save via typstyle (LazyVim default + conform)
--   - Auto-export PDF on save (exportPdf = "onSave")
--   - System fonts enabled (systemFonts = true)
--   - In-terminal live preview via tinymist-kitty.nvim (<leader>cp, Kitty graphics / Ghostty)
--   - Optional browser preview fallback via typst-preview.nvim (<leader>cB)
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

  {
    "Y-jiji/tinymist-kitty.nvim",
    ft = "typst",
    cmd = {
      "TypstTermPreview",
      "TypstTermPreviewStop",
      "TypstTermPreviewToggle",
      "TypstTermPreviewUpdate",
    },
    keys = {
      {
        "<leader>cp",
        ft = "typst",
        "<cmd>TypstTermPreviewToggle<cr>",
        desc = "Toggle Typst Terminal Preview",
      },
    },
    opts = {
      binary = "typst-term-preview",
      auto_start = false,
      dpi = 96,
      fit_mode = "width",
    },
    config = function(_, opts)
      require("typst_term_preview").setup(opts)
    end,
  },

  {
    "chomosuke/typst-preview.nvim",
    keys = {
      { "<leader>cp", false },
      {
        "<leader>cB",
        ft = "typst",
        "<cmd>TypstPreviewToggle<cr>",
        desc = "Toggle Typst Browser Preview",
      },
    },
  },
}
