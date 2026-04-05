return {
  'stevearc/conform.nvim',
  event = { 'BufWritePre' },
  cmd = { 'ConformInfo' },
  opts = {
    formatters_by_ft = {
      lua = { 'stylua' },
      python = { 'ruff_fix', 'ruff_format' },
      cpp = { 'clang_format_custom' },
      c = { 'clang_format_custom' },
      javascript = { 'prettierd', 'prettier', stop_after_first = true },
      typescript = { 'prettierd', 'prettier', stop_after_first = true },
      css = { 'prettier' },
      html = { 'prettier' },
      json = { 'jq' },
    },

    formatters = {
      clang_format_custom = {
        command = 'clang-format',
        args = function()
          return {
            '-i',
            '--style=file:loki-pre-commit/cfgs/cpp/.clang-format-hcd-chapter',
            '$FILENAME',
          }
        end,
        stdin = false,
      },
    },

    format_on_save = {
      timeout_ms = 1000,
      lsp_fallback = true,
    },
  },
}
