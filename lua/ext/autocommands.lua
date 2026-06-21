vim.api.nvim_create_autocmd('TextYankPost', {
  desc = 'Highlight when yanking (copying) text',
  group = vim.api.nvim_create_augroup('kickstart-highlight-yank', { clear = true }),
  callback = function()
    vim.highlight.on_yank()
  end,
})

vim.api.nvim_create_autocmd({ 'BufEnter', 'TermEnter', 'TermLeave' }, {
  desc = 'cd to terminal cwd on enter',
  pattern = 'term://*',
  callback = function()
    local cwd = vim.fn.resolve('/proc/' .. vim.b.terminal_job_pid .. '/cwd')
    if vim.fn.isdirectory(cwd) == 0 then
      return
    end
    vim.fn.chdir(cwd)
  end,
})

vim.api.nvim_create_autocmd('TermOpen', {
  callback = function()
    local opts = { buffer = true, silent = true }
    vim.keymap.set('n', '[[', [[?🐅<CR>]], opts)
    vim.keymap.set('n', ']]', [[/🐅<CR>]], opts)
  end,
})
