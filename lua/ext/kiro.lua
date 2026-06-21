-- Kiro CLI integration: drive `kiro` from Neovim as terminal buffers.
--
--   <leader>ki  open a new Kiro chat (run again for another)
--   <leader>kl  switch between Kiro chats open in THIS nvim
--   <leader>kf  send @file reference to the chat
--   <leader>kv  send visual selection to the chat
--   <leader>kd  send LSP diagnostics to the chat
--
-- Same architecture as ext/claude.lua: each chat is a terminal buffer in the
-- current window, no splits. Navigate them like any other buffer.

local M = {}

---------------------------------------------------------------------------
-- Terminal helpers
---------------------------------------------------------------------------

local function current_dir()
  if vim.bo.filetype == "oil" then
    local ok, dir = pcall(function() return require("oil").get_current_dir() end)
    if ok and dir then return (dir:gsub("/+$", "")) end
  end
  return vim.fn.getcwd()
end

local function chat_label(mark)
  return ("Kiro #%d · %s"):format(mark.seq or 0, mark.name or mark.project or "kiro")
end

local function open_chat(cmd, cwd)
  cwd = cwd or current_dir()
  vim.cmd("enew")
  local buf = vim.api.nvim_get_current_buf()
  vim.fn.jobstart(cmd, { term = true, cwd = cwd })
  M._seq = (M._seq or 0) + 1
  local mark = { cwd = cwd, project = vim.fn.fnamemodify(cwd, ":t"), seq = M._seq }
  vim.b[buf].kiro = mark
  pcall(vim.api.nvim_buf_set_name, buf, chat_label(mark))
  vim.cmd("startinsert")
end

local function focus_buf(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
  local wins = vim.fn.win_findbuf(buf)
  if #wins > 0 then
    vim.api.nvim_set_current_win(wins[1])
  else
    vim.api.nvim_set_current_buf(buf)
  end
  vim.cmd("startinsert")
end

function M.fix_keys(buf)
  local opts = { buffer = buf, nowait = true }
  vim.keymap.set("t", "<Esc>", "<Esc>", vim.tbl_extend("force", opts, { desc = "Kiro: Esc to TUI" }))
  vim.keymap.set("t", "<C-q>", [[<C-\><C-n>]], vim.tbl_extend("force", opts, { desc = "Kiro: Neovim normal mode" }))
  for key, dir in pairs({ h = "Left", j = "Down", k = "Up", l = "Right" }) do
    vim.keymap.set("t", "<C-" .. key .. ">", "<cmd>TmuxNavigate" .. dir .. "<cr>",
      vim.tbl_extend("force", opts, { desc = "Window " .. dir }))
  end
end

---------------------------------------------------------------------------
-- Buffer tracking
---------------------------------------------------------------------------

function M.open_buffers()
  local res = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local mark = vim.b[buf].kiro
      if type(mark) == "table" then
        res[#res + 1] = { buf = buf, cwd = mark.cwd, project = mark.project, name = mark.name, seq = mark.seq }
      end
    end
  end
  return res
end

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------

function M.new()
  open_chat({ "kiro-cli" })
end

function M.rename(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local mark = vim.b[buf].kiro
  if type(mark) ~= "table" then
    return vim.notify("Not a Kiro chat buffer", vim.log.levels.WARN, { title = "Kiro" })
  end
  vim.ui.input({ prompt = "Name this chat: ", default = mark.name or mark.project }, function(name)
    if not name or vim.trim(name) == "" then return end
    mark.name = vim.trim(name)
    vim.b[buf].kiro = mark
    pcall(vim.api.nvim_buf_set_name, buf, chat_label(mark))
  end)
end

-- Switch between Kiro chats open in this nvim.
function M.live()
  local bufs = M.open_buffers()
  if #bufs == 0 then
    return vim.notify("No Kiro chats open. Start one with <leader>ki.", vim.log.levels.INFO, { title = "Kiro" })
  end
  vim.ui.select(bufs, {
    prompt = "Kiro chats",
    format_item = function(b) return ("#%d %s"):format(b.seq, b.name or b.project) end,
  }, function(b)
    if b then focus_buf(b.buf) end
  end)
end

---------------------------------------------------------------------------
-- Send context to chat
---------------------------------------------------------------------------

local function with_chat(cb)
  local bufs = M.open_buffers()
  if #bufs == 0 then
    return vim.notify("No Kiro chat open. Start one with <leader>ki.", vim.log.levels.WARN, { title = "Kiro" })
  end
  if #bufs == 1 then return cb(bufs[1]) end
  local visible = vim.tbl_filter(function(b) return #vim.fn.win_findbuf(b.buf) > 0 end, bufs)
  if #visible == 1 then return cb(visible[1]) end
  vim.ui.select(bufs, {
    prompt = "Send to which Kiro chat?",
    format_item = function(b) return ("#%d %s"):format(b.seq, b.name or b.project) end,
  }, function(b)
    if b then cb(b) end
  end)
end

local function paste_to(b, text)
  local chan = vim.bo[b.buf].channel
  if not chan or chan <= 0 then return end
  vim.fn.chansend(chan, "\27[200~" .. text .. "\27[201~")
  vim.notify("Sent to Kiro", vim.log.levels.INFO, { title = "Kiro" })
end

function M.send_file()
  local path = vim.fn.expand("%:p")
  if path == "" then return vim.notify("No file in buffer", vim.log.levels.WARN, { title = "Kiro" }) end
  with_chat(function(b)
    local cwd = (b.cwd or vim.fn.getcwd()):gsub("/+$", "")
    local rel = (path:sub(1, #cwd + 1) == cwd .. "/") and path:sub(#cwd + 2) or path
    paste_to(b, "@" .. rel .. " ")
  end)
end

function M.send_selection()
  local region = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = vim.fn.mode() })
  local text = table.concat(region, "\n")
  local ref = vim.fn.expand("%:.")
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
  if vim.trim(text) == "" then return end
  with_chat(function(b)
    paste_to(b, ("In `%s`:\n```\n%s\n```\n"):format(ref, text))
  end)
end

function M.send_diagnostics()
  local diags = vim.diagnostic.get(0)
  if #diags == 0 then
    return vim.notify("No diagnostics in this buffer", vim.log.levels.INFO, { title = "Kiro" })
  end
  local ref = vim.fn.expand("%:.")
  local lines = {}
  for _, d in ipairs(diags) do
    lines[#lines + 1] = ("%s:%d  %s: %s"):format(
      ref, (d.lnum or 0) + 1,
      vim.diagnostic.severity[d.severity] or "?",
      (d.message or ""):gsub("%s+", " ")
    )
  end
  with_chat(function(b)
    paste_to(b, "Diagnostics:\n" .. table.concat(lines, "\n") .. "\n")
  end)
end

---------------------------------------------------------------------------
-- Wiring
---------------------------------------------------------------------------

function M.setup()
  vim.api.nvim_create_autocmd("TermOpen", {
    group = vim.api.nvim_create_augroup("kiro-term", { clear = true }),
    callback = function(ev)
      if vim.api.nvim_buf_get_name(ev.buf):match("//%d+:.-kiro") then
        M.fix_keys(ev.buf)
      end
    end,
  })

  local map = vim.keymap.set
  map("n", "<leader>ki", M.new, { desc = "[K]iro: new chat" })
  map("n", "<leader>kr", M.rename, { desc = "[K]iro: [r]ename chat" })
  map("n", "<leader>kl", M.live, { desc = "[K]iro: [l]ive chats" })
  map("n", "<leader>kf", M.send_file, { desc = "[K]iro: send @[f]ile" })
  map("x", "<leader>kv", M.send_selection, { desc = "[K]iro: send selection" })
  map("n", "<leader>kd", M.send_diagnostics, { desc = "[K]iro: send [d]iagnostics" })
end

return M
