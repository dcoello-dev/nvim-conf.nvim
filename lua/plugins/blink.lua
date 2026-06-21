return {
  'saghen/blink.cmp',
  dependencies = {
    'rafamadriz/friendly-snippets',
    'moyiz/blink-emoji.nvim',
    'L3MON4D3/LuaSnip',
  },
  version = 'v0.*', -- Usa v0.* para máxima estabilidad en 2026

  opts = {
    keymap = {
      preset = 'none',
      ['<C-p>'] = { 'select_prev', 'fallback' },
      ['<C-n>'] = { 'select_next', 'fallback' },
      ['<Tab>'] = { 'accept', 'fallback' },
      ['<C-space>'] = { 'show', 'show_documentation', 'hide_documentation' },
      ['<C-e>'] = { 'hide' },
    },

    snippets = {
      preset = 'luasnip',
      expand = function(snippet)
        require('luasnip').lsp_expand(snippet)
      end,
      active = function(filter)
        if filter and filter.direction then
          return require('luasnip').jumpable(filter.direction)
        end
        return require('luasnip').in_snippet()
      end,
      jump = function(direction)
        require('luasnip').jump(direction)
      end,
    },

    sources = {
      -- Asegúrate de que 'snippets' sea el primero o segundo para que se vea
      default = { 'snippets', 'lsp', 'path', 'buffer', 'emoji' },
      providers = {
        snippets = {
          name = 'Snippets',
          module = 'blink.cmp.sources.snippets',
          score_offset = 1000, -- Prioridad ultra alta para debug
        },
        emoji = {
          module = 'blink-emoji',
          name = 'Emoji',
          score_offset = 15,
          should_show_items = function()
            return vim.tbl_contains({ 'gitcommit', 'markdown' }, vim.o.filetype)
          end,
        },
      },
    },
  },
  config = function(_, opts)
    local ls = require 'luasnip'

    -- Definimos un snippet de prueba para Python directamente en Lua
    ls.add_snippets('python', {
      ls.s('testlua', {
        ls.t "print('Snippet cargado desde Lua con éxito')",
      }),
    })

    -- También uno para gitcommit para que pruebes el que querías
    ls.add_snippets('gitcommit', {
      ls.s('gc', {
        ls.t 'feat: [',
        ls.f(function()
          -- Intenta obtener la rama de git, si falla devuelve 'main'
          local handle = io.popen 'git rev-parse --abbrev-ref HEAD 2>/dev/null'
          local result = handle:read('*a'):gsub('\n', '')
          handle:close()
          return result ~= '' and result or 'branch'
        end, {}),
        ls.t '] ',
        ls.i(1, 'mensaje'),
      }),
    })

    -- Inicializar Blink con tus opciones
    require('blink.cmp').setup(opts)
  end,
}
