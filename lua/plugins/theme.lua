return {
  {
    'dcoello-dev/monokai-old.nvim',
    lazy = false,
    priority = 1000,
    config = function()
      vim.cmd.colorscheme 'monokai'
      vim.cmd.hi 'Comment gui=none'
      vim.api.nvim_set_hl(0, 'LineNr', {fg = '#ff4e00', bold = true})
      vim.api.nvim_set_hl(0, 'CursorLineNr', {fg = '#80FF33', bold = true})
      vim.api.nvim_set_hl(0, 'Blamer', {fg = '#ff4e00', bold = true})
      vim.api.nvim_set_hl(0, 'Visual',
        {fg = "#eb03fc", bg = "#35fc03", bold = true})
      vim.cmd('highlight Normal guibg=none')
      vim.g.blamer_enabled = true
      vim.g.blamer_delay = 500
    end
  },
  { -- Useful plugin to show you pending keybinds.
    'folke/which-key.nvim',
    event = 'VimEnter', -- Sets the loading event to 'VimEnter'
    config = function() -- This is the function that runs, AFTER loading
      require('which-key').setup()

      -- Document existing key chains
      require('which-key').add {
        { '<leader>a', group = 'AI / Claude' },
        { '<leader>c', group = '[C]ode' },
        { '<leader>d', group = '[D]ocument' },
        { '<leader>r', group = '[R]ename' },
        { '<leader>s', group = '[S]earch' },
        { '<leader>w', group = '[W]orkspace' },
      }
    end
  },
  {
    'nvim-lualine/lualine.nvim',
    config = function()
      require('lualine').setup {
        options = {
          icons_enabled = true,
          component_separators = '|',
          section_separators = ''
        },
        sections = {
          lualine_x = {
            {
              function() return require('ext.claude').ready_status() end,
              color = {fg = "#9ece6a"}  -- green: chats ready for you
            },
            {
              function() return require('ext.claude').thinking_status() end,
              color = {fg = "#e0af68"}  -- amber: chats still thinking
            },
            {
              function() return require('ext.claude').tasks_status() end,
              color = {fg = "#7aa2f7"}  -- blue: background delegated tasks
            },
            {
              color = {fg = "#ff9e64"}
            },
            {
              color = {fg = "#ff9e64"}
            }
          }
        }
      }
    end
  }
}
