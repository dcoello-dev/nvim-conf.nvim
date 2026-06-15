-- Claude Code integration: drive the `claude` CLI from Neovim (uses your
-- Max subscription via the CLI — no API keys).
--
--   <leader>ai  open a new Claude chat here (run it again for another). Each
--               is a buffer named "Claude · <project>", so it reads clearly
--               in the buffers picker (<leader><leader>).
--   <leader>as  fuzzy-pick ANY session across ALL projects, with a transcript
--               preview; resume the chosen one in its own cwd. Live sessions
--               are marked (◉ here / ● elsewhere) and protected from being
--               duplicated; <c-x> or dd deletes the selected session(s).
--   <leader>al  switch between Claude chats open in THIS nvim
--
-- Every chat opens as a terminal buffer in the current window (no split) —
-- navigate them like any other buffer. A session is one append-only JSONL
-- transcript under ~/.claude/projects; two `claude` processes writing the
-- same transcript corrupt it, so resuming a live session focuses the existing
-- buffer (if it's here) or offers a --fork-session copy (if it's running
-- elsewhere) instead of duplicating it.
--
-- Listing/rendering/detection are plain Lua (no plugin deps) — the same shape
-- a future argos viewer would reuse. Snacks is only touched in the actions.

local M = {}

local data_picker = require("ext.data_picker")
local PROJECTS = vim.fn.expand("~/.claude/projects")

---------------------------------------------------------------------------
-- JSONL parsing helpers (no plugin deps)
---------------------------------------------------------------------------

local function first_text(content)
  if type(content) == "string" then
    return content
  end
  if type(content) == "table" then
    for _, block in ipairs(content) do
      if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
        return block.text
      end
    end
  end
  return nil
end

local function render_content(content)
  if type(content) == "string" then
    return content
  end
  if type(content) ~= "table" then
    return ""
  end
  local parts = {}
  for _, block in ipairs(content) do
    if type(block) == "table" then
      if block.type == "text" and block.text then
        parts[#parts + 1] = block.text
      elseif block.type == "tool_use" then
        parts[#parts + 1] = "*[tool → " .. (block.name or "?") .. "]*"
      elseif block.type == "tool_result" then
        parts[#parts + 1] = "*[tool result]*"
      end
    end
  end
  return table.concat(parts, "\n")
end

local function reltime(t)
  local d = os.time() - t
  if d < 60 then
    return "just now"
  elseif d < 3600 then
    return math.floor(d / 60) .. "m ago"
  elseif d < 86400 then
    return math.floor(d / 3600) .. "h ago"
  elseif d < 604800 then
    return math.floor(d / 86400) .. "d ago"
  else
    return math.floor(d / 604800) .. "w ago"
  end
end

local function read_meta(file)
  local cwd, msg
  for _, line in ipairs(vim.fn.readfile(file, "", 80)) do
    if line ~= "" then
      local ok, rec = pcall(vim.json.decode, line)
      if ok and type(rec) == "table" then
        if not cwd and type(rec.cwd) == "string" then
          cwd = rec.cwd
        end
        if not msg and rec.type == "user" and type(rec.message) == "table" then
          local t = first_text(rec.message.content)
          if t then
            t = vim.trim(vim.split(t, "\n", { plain = true })[1] or "")
            -- first message with substance: skip "." / acks, command & system
            -- tags (<…>), and interrupt markers ([…]). This user opens most
            -- sessions with ".", so the first real prompt is the useful label.
            if #t >= 4 and not t:match("^<") and not t:match("^%[") then
              msg = t
            end
          end
        end
      end
      if cwd and msg then
        break
      end
    end
  end
  return cwd, msg
end

---------------------------------------------------------------------------
-- Live-session detection
---------------------------------------------------------------------------

-- Inspect a terminal buffer running `claude`: term://<cwd>//<pid>:<cmd>.
local function parse_claude_buf(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  -- our own marker, set by open_chat — survives renaming the buffer for a
  -- clean entry in the buffers picker
  local mark = vim.b[buf].claude
  if type(mark) == "table" then
    return {
      buf = buf,
      cwd = mark.cwd,
      id = mark.id,
      project = mark.project or "claude",
      name = mark.name,
      seq = mark.seq,
    }
  end
  -- fallback: a claude terminal opened outside this module
  if vim.bo[buf].buftype ~= "terminal" then
    return nil
  end
  local cwd, cmd = vim.api.nvim_buf_get_name(buf):match("^term://(.-)//%d+:(.*)$")
  if not cmd or not cmd:find("claude", 1, true) then
    return nil
  end
  return {
    buf = buf,
    cwd = (cwd ~= "" and cwd) or nil,
    id = cmd:match("%-%-resume%s+(%S+)"),
    project = (cwd ~= "" and vim.fn.fnamemodify(cwd, ":t")) or "claude",
  }
end

-- Claude panels open in THIS nvim.
function M.open_buffers()
  local res = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local info = parse_claude_buf(buf)
      if info then
        res[#res + 1] = info
      end
    end
  end
  return res
end

-- `claude` processes running outside this nvim (tmux, other terminals), via
-- /proc. `ids` = sessions resumed by id (exact). `cwd_count` = how many live
-- `claude` per cwd; a fresh `claude .` can't be tied to a transcript from the
-- outside, so the most-recent N sessions in each active cwd are treated as
-- live (best effort). Assumes the native `claude` binary (comm == "claude").
local function external_live()
  local live = { ids = {}, cwd_count = {} }
  if vim.fn.isdirectory("/proc") == 0 then
    return live
  end
  local script = [[
for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
  read comm < /proc/$p/comm 2>/dev/null || continue
  [ "$comm" = claude ] || continue
  echo "$(readlink /proc/$p/cwd 2>/dev/null)|$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)"
done
]]
  for _, line in ipairs(vim.fn.systemlist(script)) do
    local cwd, cmd = line:match("^(.-)|(.*)$")
    if cmd then
      local id = cmd:match("%-%-resume%s+(%S+)")
      if id then
        live.ids[id] = true
      end
      if cwd and cwd ~= "" then
        live.cwd_count[cwd] = (live.cwd_count[cwd] or 0) + 1
      end
    end
  end
  return live
end

---------------------------------------------------------------------------
-- Plugin-free data API (headless-testable)
---------------------------------------------------------------------------

-- Every top-level session, newest first, each tagged with its live status:
--   "nvim" = open as a panel here · "ext" = running elsewhere · nil = idle.
function M.list_sessions()
  local ext = external_live()
  local open_ids = {}
  for _, b in ipairs(M.open_buffers()) do
    if b.id then
      open_ids[b.id] = true
    end
  end

  local items = {}
  for _, file in ipairs(vim.fn.glob(PROJECTS .. "/*/*.jsonl", true, true)) do
    local cwd, msg = read_meta(file)
    local mtime = vim.fn.getftime(file)
    local project = cwd and vim.fn.fnamemodify(cwd, ":t")
      or (vim.fn.fnamemodify(file, ":h:t"):gsub("^%-", ""))
    items[#items + 1] = {
      file = file,
      id = vim.fn.fnamemodify(file, ":t:r"),
      cwd = cwd,
      project = project,
      mtime = mtime,
      time_rel = reltime(mtime),
      msg = msg or "(no prompt)",
      text = project .. " " .. (msg or ""),
    }
  end
  table.sort(items, function(a, b)
    return a.mtime > b.mtime
  end)

  local budget = vim.deepcopy(ext.cwd_count)
  for _, it in ipairs(items) do
    if open_ids[it.id] then
      it.live = "nvim"
    elseif ext.ids[it.id] then
      it.live = "ext"
      if it.cwd and budget[it.cwd] then
        budget[it.cwd] = budget[it.cwd] - 1
      end
    elseif it.cwd and (budget[it.cwd] or 0) > 0 then
      it.live = "ext"
      budget[it.cwd] = budget[it.cwd] - 1
    end
  end
  return items
end

function M.render(item, max_turns)
  max_turns = max_turns or 60
  local out = {
    "# " .. item.project .. "  ·  " .. item.time_rel,
    "",
    item.cwd and ("`" .. item.cwd .. "`") or "",
    "`session " .. item.id .. "`",
    "",
    "---",
  }
  local turns = 0
  for _, line in ipairs(vim.fn.readfile(item.file, "", 800)) do
    if line ~= "" and turns < max_turns then
      local ok, rec = pcall(vim.json.decode, line)
      if ok and type(rec) == "table" and type(rec.message) == "table" then
        local text = vim.trim(render_content(rec.message.content))
        if text ~= "" then
          out[#out + 1] = ""
          out[#out + 1] = rec.type == "user" and "### 🧑 user" or "### 🤖 assistant"
          for _, l in ipairs(vim.split(text, "\n", { plain = true })) do
            out[#out + 1] = l
          end
          turns = turns + 1
        end
      end
    end
  end
  if turns >= max_turns then
    out[#out + 1] = ""
    out[#out + 1] = "*… (truncated — open the session to see the rest)*"
  end
  return out
end

---------------------------------------------------------------------------
-- Terminal helpers (Snacks)
---------------------------------------------------------------------------

-- Open `cmd` as a terminal in a NEW buffer in the current window — no split,
-- so Claude chats are just buffers you switch between.
-- Where a new chat should start: the folder you're browsing in oil if that's
-- the current buffer (its getcwd() is unrelated to what you're viewing),
-- otherwise Neovim's cwd.
local function current_dir()
  if vim.bo.filetype == "oil" then
    local ok, dir = pcall(function()
      return require("oil").get_current_dir()
    end)
    if ok and dir then
      return (dir:gsub("/+$", "")) -- strip trailing slash so :t gives the name
    end
  end
  return vim.fn.getcwd()
end

-- A buffer's display name: a stable, unique #id plus its custom name or
-- project. The #id keeps two chats in the same project from ever colliding.
local function chat_label(mark)
  return ("Claude #%d · %s"):format(mark.seq or 0, mark.name or mark.project or "claude")
end

local function open_chat(cmd, cwd)
  cwd = cwd or current_dir()
  vim.cmd("enew")
  local buf = vim.api.nvim_get_current_buf()
  vim.fn.jobstart(cmd, { term = true, cwd = cwd })
  local id
  for i, a in ipairs(cmd) do
    if a == "--resume" then
      id = cmd[i + 1]
    end
  end
  M._seq = (M._seq or 0) + 1
  local mark = { id = id, cwd = cwd, project = vim.fn.fnamemodify(cwd, ":t"), seq = M._seq }
  vim.b[buf].claude = mark
  pcall(vim.api.nvim_buf_set_name, buf, chat_label(mark))
  vim.cmd("startinsert")
end

-- Show a Claude buffer: jump to its window if it's visible, else swap the
-- current window to it (still no split).
local function focus_buf(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local wins = vim.fn.win_findbuf(buf)
  if #wins > 0 then
    vim.api.nvim_set_current_win(wins[1])
  else
    vim.api.nvim_set_current_buf(buf)
  end
  vim.cmd("startinsert")
end

-- Let Claude's TUI own keys our global terminal maps would otherwise steal.
function M.fix_keys(buf)
  local opts = { buffer = buf, nowait = true }
  vim.keymap.set("t", "<Esc>", "<Esc>", vim.tbl_extend("force", opts, { desc = "Claude: Esc to TUI" }))
  vim.keymap.set("t", "<C-q>", [[<C-\><C-n>]], vim.tbl_extend("force", opts, { desc = "Claude: Neovim normal mode" }))
  for key, dir in pairs({ h = "Left", j = "Down", k = "Up", l = "Right" }) do
    vim.keymap.set("t", "<C-" .. key .. ">", "<cmd>TmuxNavigate" .. dir .. "<cr>",
      vim.tbl_extend("force", opts, { desc = "Window " .. dir }))
  end
end

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------

-- A brand-new chat buffer. Run <leader>ai again for another one; switch
-- between them with <leader>al.
function M.new()
  open_chat({ "claude" })
end

-- Give the current chat a custom name (the #id is always kept for uniqueness).
function M.rename(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local mark = vim.b[buf].claude
  if type(mark) ~= "table" then
    return vim.notify("Not a Claude chat buffer", vim.log.levels.WARN, { title = "Claude" })
  end
  vim.ui.input({ prompt = "Name this chat: ", default = mark.name or mark.project }, function(name)
    if not name or vim.trim(name) == "" then
      return
    end
    mark.name = vim.trim(name)
    vim.b[buf].claude = mark
    pcall(vim.api.nvim_buf_set_name, buf, chat_label(mark))
    vim.notify(("Renamed to #%d %s"):format(mark.seq or 0, mark.name), vim.log.levels.INFO, { title = "Claude" })
  end)
end

-- Resume a session, without ever duplicating a live one.
function M.resume(item)
  if item.id then
    for _, b in ipairs(M.open_buffers()) do
      if b.id == item.id then -- already a panel here → just go to it
        return focus_buf(b.buf)
      end
    end
  end
  if item.live == "ext" then
    local choice = vim.fn.confirm(
      ('"%s" looks live elsewhere (tmux / another terminal).\nResuming the same session twice can corrupt its transcript.')
        :format(item.msg ~= "" and item.msg:sub(1, 48) or item.project),
      "&Fork a safe copy\n&Open anyway\n&Cancel",
      1
    )
    if choice == 0 or choice == 3 then
      return
    elseif choice == 1 then
      return open_chat({ "claude", "--resume", item.id, "--fork-session" }, item.cwd)
    end
  end
  open_chat({ "claude", "--resume", item.id }, item.cwd)
end

-- Read the Claude TUI's current screen from its terminal buffer and classify
-- it: "working" when the "esc to interrupt" hint is showing (Claude is
-- generating / running tools), otherwise "idle" (done, waiting for you). When
-- working, also return the activity word it's animating ("Doodling", …).
function M.chat_state(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return "idle"
  end
  local n = vim.api.nvim_buf_line_count(buf)
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, math.max(0, n - 80), -1, false), "\n")
  if text:find("esc to interrupt", 1, true) then
    return "working", text:match("([%w%-]+)…%s*%(")
  end
  return "idle"
end

---------------------------------------------------------------------------
-- Status watcher: notify when a chat finishes, feed the statusline
---------------------------------------------------------------------------

M._states = M._states or {}
M._focused = true

-- Fire a Windows toast (WSL) so a finished chat reaches you even when nvim
-- isn't focused. Best-effort and async; silently no-ops without powershell.
local function os_notify(title, msg)
  if vim.fn.executable("powershell.exe") == 0 then
    return
  end
  local ps = "Add-Type -AssemblyName System.Windows.Forms,System.Drawing; "
    .. "$b=New-Object System.Windows.Forms.NotifyIcon; "
    .. "$b.Icon=[System.Drawing.SystemIcons]::Information; $b.Visible=$true; "
    .. ("$b.ShowBalloonTip(5000,'%s','%s','Info'); Start-Sleep -Seconds 5; $b.Dispose()"):format(
      title:gsub("'", "''"),
      msg:gsub("'", "''")
    )
  pcall(vim.fn.jobstart, { "powershell.exe", "-NoProfile", "-WindowStyle", "Hidden", "-Command", ps }, { detach = true })
end

-- Poll open chats; notify on a working → ready transition and keep _states
-- fresh for the statusline. Cheap (reads a few buffers' tails).
function M._poll()
  local seen, changed = {}, false
  for _, b in ipairs(M.open_buffers()) do
    seen[b.buf] = true
    local state = M.chat_state(b.buf)
    if M._states[b.buf] == "working" and state == "idle" then
      vim.notify(b.project .. " is ready for you", vim.log.levels.INFO, { title = "Claude", icon = "󰚩" })
      if not M._focused then
        os_notify("Claude", b.project .. " is ready for you")
      end
    end
    if M._states[b.buf] ~= state then
      changed = true
    end
    M._states[b.buf] = state
  end
  for buf in pairs(M._states) do
    if not seen[buf] then
      M._states[buf], changed = nil, true
    end
  end
  if changed then
    pcall(vim.cmd, "redrawstatus")
  end
end

-- Count open chats by state from the last poll.
local function counts()
  local thinking, ready = 0, 0
  for buf, st in pairs(M._states) do
    if vim.api.nvim_buf_is_valid(buf) then
      if st == "working" then
        thinking = thinking + 1
      else
        ready = ready + 1
      end
    end
  end
  return thinking, ready
end

-- lualine components — split so ready (the one you care about) and thinking
-- can carry their own colours.
function M.ready_status()
  local _, ready = counts()
  return ready > 0 and ("✓ %d ready"):format(ready) or ""
end

function M.thinking_status()
  local thinking = counts()
  return thinking > 0 and ("󰚩 %d"):format(thinking) or ""
end

-- combined single-string variant (no per-part colour), kept for convenience.
function M.statusline()
  local thinking, ready = counts()
  local parts = {}
  if ready > 0 then
    parts[#parts + 1] = ("✓ %d ready"):format(ready)
  end
  if thinking > 0 then
    parts[#parts + 1] = ("󰚩 %d"):format(thinking)
  end
  return table.concat(parts, "  ")
end

-- Switch between Claude chats open in THIS nvim, showing whether each is still
-- thinking (●, yellow) or ready for you (✓, green). Refreshes itself live.
function M.live()
  if #M.open_buffers() == 0 then
    return vim.notify(
      "No Claude chats open in this nvim yet.\nStart one with <leader>ai, or resume one with <leader>as.",
      vim.log.levels.INFO,
      { title = "Claude" }
    )
  end
  local timer
  local picker = Snacks.picker.pick({
    title = "Claude chats (this nvim)",
    finder = function()
      local items = {}
      for _, b in ipairs(M.open_buffers()) do
        local state, act = M.chat_state(b.buf)
        items[#items + 1] = {
          buf = b.buf,
          id = b.id,
          project = b.project,
          name = b.name,
          seq = b.seq,
          state = state,
          act = act,
          label = b.id and ("resume " .. b.id:sub(1, 8)) or "new chat",
          text = (b.name or b.project) .. " " .. state,
        }
      end
      return items
    end,
    format = function(item)
      local working = item.state == "working"
      return {
        working and { "● ", "DiagnosticWarn" } or { "✓ ", "DiagnosticOk" },
        { ("%-20s"):format(("#%d %s"):format(item.seq or 0, item.name or item.project)), "SnacksPickerDirectory" },
        working and { "thinking" .. (item.act and (" · " .. item.act .. "…") or ""), "DiagnosticWarn" }
          or { "ready", "DiagnosticOk" },
        { "   " .. item.label, "SnacksPickerComment" },
      }
    end,
    confirm = function(picker, item)
      picker:close()
      focus_buf(item.buf)
    end,
    on_close = function()
      if timer then
        pcall(function()
          timer:stop()
          timer:close()
        end)
        timer = nil
      end
    end,
  })
  local last_sig
  timer = vim.uv.new_timer()
  timer:start(1200, 1200, vim.schedule_wrap(function()
    if not (picker and not picker.closed) then
      return
    end
    -- Only redraw when a chat's state actually changed; otherwise leave the
    -- picker (and your cursor) completely alone.
    local sig = {}
    for _, b in ipairs(M.open_buffers()) do
      sig[#sig + 1] = b.buf .. ":" .. tostring(M.chat_state(b.buf))
    end
    sig = table.concat(sig, ",")
    if sig == last_sig then
      return
    end
    last_sig = sig
    -- keep the cursor where you left it (find() would snap it to the top)
    picker.list:set_target(picker.list.cursor, picker.list.top, { force = true })
    picker:find()
  end))
end

-- Delete the selected session transcript(s) from disk. Live sessions are
-- protected. Refreshes the picker by re-running its finder.
local function delete_sessions(picker)
  local keep_live, victims = 0, {}
  for _, it in ipairs(picker:selected({ fallback = true })) do
    if it.live then
      keep_live = keep_live + 1
    elseif it.file then
      victims[#victims + 1] = it
    end
  end
  if #victims == 0 then
    return Snacks.notify.warn("Nothing to delete (live sessions are protected)", { title = "Claude" })
  end
  local ok = vim.fn.confirm(
    ("Delete %d session(s) from disk? This cannot be undone."):format(#victims),
    "&Yes\n&No",
    2
  )
  if ok ~= 1 then
    return
  end
  for _, it in ipairs(victims) do
    vim.fn.delete(it.file) -- the transcript
    vim.fn.delete((it.file:gsub("%.jsonl$", "")), "rf") -- its subagents dir, if any
  end
  Snacks.notify.info(
    ("Deleted %d session(s)%s"):format(#victims, keep_live > 0 and (", kept %d live"):format(keep_live) or ""),
    { title = "Claude" }
  )
  picker.list:set_selected()
  picker.list:set_target()
  picker:find()
end

-- Text of the last assistant message in a transcript.
local function last_response(file)
  local last
  for _, line in ipairs(vim.fn.readfile(file)) do
    if line ~= "" then
      local ok, rec = pcall(vim.json.decode, line)
      if ok and type(rec) == "table" and rec.type == "assistant" and type(rec.message) == "table" then
        local c, parts = rec.message.content, {}
        if type(c) == "string" then
          parts[1] = c
        elseif type(c) == "table" then
          for _, blk in ipairs(c) do
            if type(blk) == "table" and blk.type == "text" and blk.text then
              parts[#parts + 1] = blk.text
            end
          end
        end
        local t = vim.trim(table.concat(parts, "\n"))
        if t ~= "" then
          last = t
        end
      end
    end
  end
  return last
end

-- Picker action: yank the highlighted session's last response.
local function yank_last(picker)
  local item = picker:selected({ fallback = true })[1]
  if not item or not item.file then
    return
  end
  local t = last_response(item.file)
  if not t then
    return Snacks.notify.warn("No assistant response in this session", { title = "Claude" })
  end
  vim.fn.setreg("+", t)
  vim.fn.setreg('"', t)
  Snacks.notify.info(("Yanked last response (%d chars)"):format(#t), { title = "Claude" })
end

-- Strip code blocks and markdown so a spoken response sounds natural.
local function clean_for_speech(text)
  text = text:gsub("```[^\n]*\n.-```", " (code omitted) ")
  text = text:gsub("`([^`]*)`", "%1")
  text = text:gsub("[*_#>`]", "")
  return text
end

-- Picker action: read the highlighted session's last response aloud.
local function speak_response(picker)
  local item = picker:selected({ fallback = true })[1]
  if not item or not item.file then
    return
  end
  local t = last_response(item.file)
  if not t then
    return Snacks.notify.warn("No response to read in this session", { title = "Claude" })
  end
  M.speak(clean_for_speech(t))
end

-- Shared rendering for the session pickers.
local function session_format(item)
  local mark = ({
    nvim = { "◉ ", "DiagnosticOk" },
    ext = { "● ", "DiagnosticWarn" },
  })[item.live] or { "  ", "Normal" }
  return {
    mark,
    { ("%-15s"):format(item.project), "SnacksPickerDirectory" },
    { " " },
    { ("%-9s"):format(item.time_rel), "SnacksPickerComment" },
    { " " },
    { (item.msg):sub(1, 80), "SnacksPickerLabel" },
  }
end

local function session_preview(ctx)
  ctx.preview:reset()
  ctx.preview:set_lines(M.render(ctx.item))
  ctx.preview:highlight({ ft = "markdown" })
  ctx.preview:set_title(ctx.item.project .. " / " .. ctx.item.id:sub(1, 8))
  return true
end

-- Fuzzy-pick across all sessions, preview the transcript, resume on <CR>,
-- delete with <c-x> / dd (Tab multi-selects).
function M.sessions()
  data_picker.pick({
    title = "Claude sessions",
    items = function()
      return M.list_sessions()
    end,
    format = session_format,
    preview = session_preview,
    confirm = function(item)
      M.resume(item)
    end,
    actions = {
      delete_session = delete_sessions,
      yank_response = yank_last,
      speak_response = speak_response,
    },
    win = {
      input = {
        keys = {
          ["<c-x>"] = { "delete_session", mode = { "n", "i" } },
          ["<c-y>"] = { "yank_response", mode = { "n", "i" } },
          ["<c-s>"] = { "speak_response", mode = { "n", "i" } },
        },
      },
      list = {
        keys = { ["dd"] = "delete_session", ["y"] = "yank_response", ["S"] = "speak_response" },
      },
    },
  })
end

-- Search transcript contents (ripgrep) and show the sessions that mention it.
function M.search()
  if vim.fn.executable("rg") == 0 then
    return vim.notify("ripgrep (rg) is required for history search", vim.log.levels.WARN, { title = "Claude" })
  end
  vim.ui.input({ prompt = "Search Claude history: " }, function(query)
    if not query or vim.trim(query) == "" then
      return
    end
    local matched = {}
    for _, f in ipairs(vim.fn.systemlist({ "rg", "-l", "-i", "-F", "--", query, PROJECTS })) do
      local session = f:match("^(.-)/subagents/") -- map a subagent hit to its session
      session = (session and session .. ".jsonl") or f
      if session:match("%.jsonl$") then
        matched[session] = true
      end
    end
    local items = {}
    for _, it in ipairs(M.list_sessions()) do
      if matched[it.file] then
        items[#items + 1] = it
      end
    end
    if #items == 0 then
      return vim.notify(("No sessions mention %q"):format(query), vim.log.levels.INFO, { title = "Claude" })
    end
    data_picker.pick({
      title = "Claude history · " .. query,
      items = items,
      format = session_format,
      preview = session_preview,
      confirm = function(item)
        M.resume(item)
      end,
    })
  end)
end

-- Bulk-delete old/empty sessions (live ones are always kept).
function M.prune()
  vim.ui.select(
    { "Empty / trivial sessions", "Older than 30 days", "Both" },
    { prompt = "Prune Claude history:" },
    function(choice)
      if not choice then
        return
      end
      local want_empty = choice ~= "Older than 30 days"
      local want_old = choice ~= "Empty / trivial sessions"
      local cutoff = os.time() - 30 * 86400
      local victims = {}
      for _, it in ipairs(M.list_sessions()) do
        if not it.live and ((want_empty and it.msg == "(no prompt)") or (want_old and it.mtime < cutoff)) then
          victims[#victims + 1] = it
        end
      end
      if #victims == 0 then
        return vim.notify("Nothing to prune", vim.log.levels.INFO, { title = "Claude" })
      end
      if vim.fn.confirm(("Delete %d session(s) from disk? Cannot be undone."):format(#victims), "&Yes\n&No", 2) ~= 1 then
        return
      end
      for _, it in ipairs(victims) do
        vim.fn.delete(it.file)
        vim.fn.delete((it.file:gsub("%.jsonl$", "")), "rf")
      end
      vim.notify(("Pruned %d session(s)"):format(#victims), vim.log.levels.INFO, { title = "Claude" })
    end
  )
end

---------------------------------------------------------------------------
-- Send editor context to a chat
---------------------------------------------------------------------------

-- Choose the chat to send to: the only one, the visible one, else ask.
local function with_chat(cb)
  local bufs = M.open_buffers()
  if #bufs == 0 then
    return vim.notify("No Claude chat open. Start one with <leader>ai.", vim.log.levels.WARN, { title = "Claude" })
  end
  if #bufs == 1 then
    return cb(bufs[1])
  end
  local visible = vim.tbl_filter(function(b)
    return #vim.fn.win_findbuf(b.buf) > 0
  end, bufs)
  if #visible == 1 then
    return cb(visible[1])
  end
  vim.ui.select(bufs, {
    prompt = "Send to which Claude chat?",
    format_item = function(b)
      return b.project .. (b.id and (" (" .. b.id:sub(1, 8) .. ")") or "")
    end,
  }, function(b)
    if b then
      cb(b)
    end
  end)
end

-- Paste text into a chat's input without submitting it (bracketed paste, so
-- newlines aren't read as Enter).
local function paste_to(b, text)
  local chan = vim.bo[b.buf].channel
  if not chan or chan <= 0 then
    return
  end
  vim.fn.chansend(chan, "\27[200~" .. text .. "\27[201~")
  vim.notify("Sent to " .. b.project, vim.log.levels.INFO, { title = "Claude" })
end

-- @-mention the current file (relative to the chat's cwd).
function M.send_file()
  local path = vim.fn.expand("%:p")
  if path == "" then
    return vim.notify("No file in the current buffer", vim.log.levels.WARN, { title = "Claude" })
  end
  with_chat(function(b)
    local cwd = (b.cwd or vim.fn.getcwd()):gsub("/+$", "")
    local rel = (path:sub(1, #cwd + 1) == cwd .. "/") and path:sub(#cwd + 2) or path
    paste_to(b, "@" .. rel .. " ")
  end)
end

-- Send the current visual selection, fenced, with its file for context.
function M.send_selection()
  local region = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = vim.fn.mode() })
  local text = table.concat(region, "\n")
  local ref = vim.fn.expand("%:.")
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
  if vim.trim(text) == "" then
    return
  end
  with_chat(function(b)
    paste_to(b, ("In `%s`:\n```\n%s\n```\n"):format(ref, text))
  end)
end

-- Send the current buffer's LSP diagnostics.
function M.send_diagnostics()
  local diags = vim.diagnostic.get(0)
  if #diags == 0 then
    return vim.notify("No diagnostics in this buffer", vim.log.levels.INFO, { title = "Claude" })
  end
  local ref = vim.fn.expand("%:.")
  local lines = {}
  for _, d in ipairs(diags) do
    lines[#lines + 1] = ("%s:%d  %s: %s"):format(
      ref,
      (d.lnum or 0) + 1,
      vim.diagnostic.severity[d.severity] or "?",
      (d.message or ""):gsub("%s+", " ")
    )
  end
  with_chat(function(b)
    paste_to(b, "Diagnostics:\n" .. table.concat(lines, "\n") .. "\n")
  end)
end

---------------------------------------------------------------------------
-- Text to speech (Windows SAPI via WSL)
---------------------------------------------------------------------------

M.tts_voice_es = "Microsoft Helena Desktop" -- Spanish voice
M.tts_voice_en = "Microsoft Zira Desktop" -- English voice
M.tts_rate = 1 -- -10 (slow) … 10 (fast)
local tts_job

-- Rough language guess (es vs en) so the right voice reads the text: Spanish
-- accent characters plus a tally of common function words; ties go to Spanish.
local ES_WORDS = {
  que = true, de = true, la = true, el = true, los = true, las = true, en = true,
  y = true, un = true, una = true, con = true, por = true, para = true, no = true,
  se = true, es = true, esto = true, esta = true, este = true, pero = true,
  como = true, su = true, lo = true, al = true, del = true, te = true, me = true,
  ya = true, hay = true, son = true, muy = true, eso = true,
}
local EN_WORDS = {
  the = true, ["and"] = true, ["of"] = true, to = true, ["in"] = true, is = true,
  that = true, it = true, ["for"] = true, with = true, on = true, this = true,
  you = true, are = true, be = true, as = true, at = true, ["or"] = true,
  ["not"] = true, ["but"] = true, your = true, have = true, will = true, can = true,
  from = true, an = true, by = true, we = true, ["if"] = true,
}

local function detect_lang(text)
  local es, en = 0, 0
  for _ in text:gmatch("\195[\128-\191]") do
    es = es + 2 -- á é í ó ú ñ ü …
  end
  for _ in text:gmatch("\194[\161\191]") do
    es = es + 2 -- ¿ ¡
  end
  for w in text:lower():gmatch("%a+") do
    if ES_WORDS[w] then
      es = es + 1
    end
    if EN_WORDS[w] then
      en = en + 1
    end
  end
  return en > es and "en" or "es"
end
M._detect_lang = detect_lang

-- Stop any current speech.
function M.stop_speak()
  if tts_job then
    pcall(vim.fn.jobstop, tts_job)
    tts_job = nil
  end
end

-- Speak text aloud via Windows SAPI. The text goes over stdin, so its length
-- and quoting are never a problem. Cancels any current speech first.
function M.speak(text)
  text = text and vim.trim(text) or ""
  if text == "" then
    return
  end
  if vim.fn.executable("powershell.exe") == 0 then
    return vim.notify("No TTS engine (powershell.exe) found", vim.log.levels.WARN, { title = "Claude" })
  end
  M.stop_speak()
  local lang = detect_lang(text)
  local name = lang == "en" and M.tts_voice_en or M.tts_voice_es
  local voice = ""
  if name and name ~= "" then
    voice = "try{$s.SelectVoice('" .. name:gsub("'", "''") .. "')}catch{}; "
  end
  local ps = "Add-Type -AssemblyName System.Speech; "
    .. "$s=New-Object System.Speech.Synthesis.SpeechSynthesizer; "
    .. voice
    .. ("$s.Rate=%d; "):format(M.tts_rate)
    .. "$t=[Console]::In.ReadToEnd(); $s.Speak($t)"
  tts_job = vim.fn.jobstart({ "powershell.exe", "-NoProfile", "-Command", ps })
  if tts_job > 0 then
    vim.fn.chansend(tts_job, text)
    vim.fn.chanclose(tts_job, "stdin")
    vim.notify(("🔊 Speaking (%s)…  (<leader>aq to stop)"):format(lang), vim.log.levels.INFO, { title = "Claude" })
  end
end

-- Speak the current visual selection.
function M.speak_selection()
  local region = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = vim.fn.mode() })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
  M.speak(table.concat(region, "\n"))
end

-- Speak the whole current buffer.
function M.speak_buffer()
  M.speak(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"))
end

-- Speak the current chat's last response (by its id, or the most recent
-- session in this directory if the chat is fresh).
function M.speak_chat()
  local mark = vim.b[vim.api.nvim_get_current_buf()].claude
  local want_id = type(mark) == "table" and mark.id or nil
  local cwd = (type(mark) == "table" and mark.cwd) or current_dir()
  local file
  for _, it in ipairs(M.list_sessions()) do -- newest first
    if want_id then
      if it.id == want_id then
        file = it.file
        break
      end
    elseif it.cwd == cwd then
      file = it.file
      break
    end
  end
  if not file then
    return vim.notify("No session found to read", vim.log.levels.INFO, { title = "Claude" })
  end
  local t = last_response(file)
  if t then
    M.speak(clean_for_speech(t))
  else
    vim.notify("No response yet", vim.log.levels.INFO, { title = "Claude" })
  end
end

-- Smart entry: in a chat buffer read Claude's last reply, otherwise the file.
function M.speak_smart()
  if type(vim.b[vim.api.nvim_get_current_buf()].claude) == "table" then
    M.speak_chat()
  else
    M.speak_buffer()
  end
end

---------------------------------------------------------------------------
-- Voice: push-to-talk dictation, and voice-delegated background tasks
---------------------------------------------------------------------------

M.stt_bin = vim.fn.expand("~/.local/share/whisper.cpp/build/bin/whisper-cli")
M.stt_model = vim.fn.expand("~/.local/share/whisper.cpp/models/ggml-base.bin")
M.stt_source = "default" -- pulse source (the WSLg microphone)
M.delegate_perm = "acceptEdits" -- headless permission mode (or "bypassPermissions")
M._tasks = M._tasks or {}
local STT_WAV = "/tmp/nvim-stt.wav"
local rec_job, rec_cb

-- Transcribe the recording (auto es/en) and hand the text to `cb`.
local function stt_transcribe(cb)
  vim.notify("⏳ Transcribing…", vim.log.levels.INFO, { title = "Claude" })
  local out = {}
  vim.fn.jobstart({ M.stt_bin, "-m", M.stt_model, "-f", STT_WAV, "-l", "auto", "-nt" }, {
    on_stdout = function(_, data)
      for _, l in ipairs(data) do
        if l ~= "" then
          out[#out + 1] = l
        end
      end
    end,
    on_exit = function()
      local text = vim.trim((table.concat(out, " "):gsub("%[[%u%s_]+%]", " ")))
      vim.schedule(function()
        cb(text)
      end)
    end,
  })
end

-- Push-to-talk core: first call records the mic, second call stops → cb(text).
local function record(cb)
  if rec_job then
    vim.fn.chansend(rec_job, "q") -- stop; on_exit transcribes with the stored cb
    return
  end
  if vim.fn.executable(M.stt_bin) == 0 then
    return vim.notify("whisper-cli not found (build whisper.cpp)", vim.log.levels.WARN, { title = "Claude" })
  end
  rec_cb = cb
  rec_job = vim.fn.jobstart(
    { "ffmpeg", "-y", "-loglevel", "error", "-f", "pulse", "-i", M.stt_source, "-ar", "16000", "-ac", "1", STT_WAV },
    {
      on_exit = function()
        rec_job = nil
        stt_transcribe(rec_cb)
      end,
    }
  )
  if rec_job and rec_job > 0 then
    vim.notify("🎙 Recording…  (press the same key to stop)", vim.log.levels.INFO, { title = "Claude" })
  else
    rec_job = nil
    vim.notify("Could not start recording (ffmpeg / mic?)", vim.log.levels.WARN, { title = "Claude" })
  end
end

-- Insert dictated text at a saved spot (or into a chat).
local function stt_insert(text, target)
  text = text and vim.trim(text) or ""
  if text == "" then
    return vim.notify("(no speech recognized)", vim.log.levels.WARN, { title = "Claude" })
  end
  if target.is_chat and vim.api.nvim_buf_is_valid(target.buf) then
    local chan = vim.bo[target.buf].channel
    if chan and chan > 0 then
      vim.fn.chansend(chan, "\27[200~" .. text .. "\27[201~")
    end
  elseif vim.api.nvim_buf_is_valid(target.buf) then
    local lines = vim.split(text, "\n", { plain = true })
    local ok = pcall(vim.api.nvim_buf_set_text, target.buf, target.row, target.col, target.row, target.col, lines)
    local win = vim.fn.bufwinid(target.buf)
    if ok and win ~= -1 then
      local erow = target.row + #lines - 1
      local ecol = (#lines == 1) and (target.col + #lines[1]) or #lines[#lines]
      pcall(vim.api.nvim_win_set_cursor, win, { erow + 1, ecol })
    end
  end
  vim.notify("📝 " .. text, vim.log.levels.INFO, { title = "Claude (dictated)" })
end

-- <leader>aw: dictate into the buffer (or the chat you're in).
function M.dictate()
  if rec_job then
    return record() -- stop
  end
  local buf = vim.api.nvim_get_current_buf()
  local pos = vim.api.nvim_win_get_cursor(0)
  local target = { buf = buf, is_chat = type(vim.b[buf].claude) == "table", row = pos[1] - 1, col = pos[2] }
  record(function(text)
    stt_insert(text, target)
  end)
end

-- Spawn a headless `claude -p` that resolves the task in the background, in
-- place. Tracks it, reloads edited files, and notifies on completion.
local function spawn_task(instruction, target)
  instruction = vim.trim(instruction or "")
  if instruction == "" then
    return vim.notify("(no task heard)", vim.log.levels.WARN, { title = "Claude" })
  end
  local prompt
  if target.sel then
    prompt = ("%s\n\nEs sobre `%s`, líneas %d-%d:\n```\n%s\n```\n\nEdita el fichero en su sitio.")
      :format(instruction, target.relfile, target.l1, target.l2, target.sel)
  else
    prompt = ("%s\n\n(en el fichero `%s` — edítalo en su sitio.)"):format(instruction, target.relfile)
  end
  local task = {
    label = instruction:sub(1, 60),
    file = target.file,
    cwd = target.cwd,
    status = "running",
    started = os.time(),
    output = {},
  }
  table.insert(M._tasks, 1, task)
  task.job = vim.fn.jobstart({ "claude", "-p", "--output-format", "json", "--permission-mode", M.delegate_perm }, {
    cwd = target.cwd,
    on_stdout = function(_, data)
      vim.list_extend(task.output, data)
    end,
    on_exit = function(_, code)
      local ok, parsed = pcall(vim.json.decode, table.concat(task.output, "\n"))
      if ok and type(parsed) == "table" then
        task.result = parsed.result or ""
        task.session_id = parsed.session_id
        task.status = parsed.is_error and "failed" or "done"
      else
        task.result = vim.trim(table.concat(task.output, "\n"))
        task.status = (code == 0) and "done" or "failed"
      end
      task.ended = os.time()
      vim.schedule(function()
        local msg = (task.status == "done" and "✓ task done: " or "✗ task failed: ") .. task.label
        vim.notify(msg .. "  (<leader>aj)", vim.log.levels.INFO, { title = "Claude task" })
        if not M._focused then
          os_notify("Claude task", msg)
        end
        pcall(vim.cmd, "checktime") -- pull in any in-place edits
      end)
    end,
  })
  if task.job and task.job > 0 then
    vim.fn.chansend(task.job, prompt)
    vim.fn.chanclose(task.job, "stdin")
    vim.notify("🤖 Delegated: " .. task.label, vim.log.levels.INFO, { title = "Claude" })
  else
    task.status = "failed"
    vim.notify("Could not start claude -p", vim.log.levels.WARN, { title = "Claude" })
  end
end

-- Capture what a task acts on: the visual selection, or the whole file.
local function delegate_target(visual)
  local buf = vim.api.nvim_get_current_buf()
  local file = vim.api.nvim_buf_get_name(buf)
  local cwd = current_dir()
  local relfile = (file:sub(1, #cwd + 1) == cwd .. "/") and file:sub(#cwd + 2) or file
  local t = { buf = buf, file = file, cwd = cwd, relfile = relfile }
  if visual then
    local p1, p2 = vim.fn.getpos("v"), vim.fn.getpos(".")
    t.sel = table.concat(vim.fn.getregion(p1, p2, { type = vim.fn.mode() }), "\n")
    t.l1, t.l2 = math.min(p1[2], p2[2]), math.max(p1[2], p2[2])
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
  end
  return t
end

-- <leader>ag: speak a task; a background claude resolves it in place.
function M.delegate()
  if rec_job then
    return record() -- stop
  end
  local target = delegate_target(false)
  record(function(text)
    spawn_task(text, target)
  end)
end

function M.delegate_visual()
  if rec_job then
    return record()
  end
  local target = delegate_target(true)
  record(function(text)
    spawn_task(text, target)
  end)
end

-- Count of currently-running delegated tasks (for the statusline).
function M.tasks_status()
  local n = 0
  for _, t in ipairs(M._tasks) do
    if t.status == "running" then
      n = n + 1
    end
  end
  return n > 0 and ("🤖 %d"):format(n) or ""
end

-- <leader>aj: the delegated-task list — status, the result, jump to the file.
function M.tasks()
  if #M._tasks == 0 then
    return vim.notify("No delegated tasks yet (<leader>ag on a selection)", vim.log.levels.INFO, { title = "Claude" })
  end
  data_picker.pick({
    title = "Delegated tasks",
    items = M._tasks,
    format = function(t)
      local mark = ({
        running = { "● ", "DiagnosticWarn" },
        done = { "✓ ", "DiagnosticOk" },
        failed = { "✗ ", "DiagnosticError" },
      })[t.status] or { "  ", "Normal" }
      return {
        mark,
        { ("%-14s"):format(vim.fn.fnamemodify(t.file, ":t")), "SnacksPickerDirectory" },
        { "  " },
        { t.label, "SnacksPickerLabel" },
      }
    end,
    render = function(t)
      local lines = {
        "# " .. t.label,
        "",
        ("`%s` · %s%s"):format(
          vim.fn.fnamemodify(t.file, ":t"),
          t.status,
          t.session_id and (" · session " .. t.session_id:sub(1, 8)) or ""
        ),
        "",
        "---",
        "",
      }
      vim.list_extend(lines, vim.split(t.result or "(running…)", "\n", { plain = true }))
      return lines
    end,
    -- <CR> opens the session as a chat — see the whole interaction and continue.
    confirm = function(t)
      if t.session_id then
        M.resume({ id = t.session_id, cwd = t.cwd, project = vim.fn.fnamemodify(t.cwd, ":t"), msg = t.label })
      elseif t.file ~= "" then
        vim.cmd("edit " .. vim.fn.fnameescape(t.file))
      end
    end,
    -- o / <c-o>: open the edited file instead.
    actions = {
      open_file = function(picker)
        local it = picker:selected({ fallback = true })[1]
        if it and it.file ~= "" then
          picker:close()
          vim.cmd("edit " .. vim.fn.fnameescape(it.file))
        end
      end,
    },
    win = {
      input = { keys = { ["<c-o>"] = { "open_file", mode = { "n", "i" } } } },
      list = { keys = { ["o"] = "open_file" } },
    },
  })
end

---------------------------------------------------------------------------
-- Wiring
---------------------------------------------------------------------------

function M.setup()
  vim.api.nvim_create_autocmd("TermOpen", {
    group = vim.api.nvim_create_augroup("claude-term", { clear = true }),
    callback = function(ev)
      if vim.api.nvim_buf_get_name(ev.buf):match("//%d+:.-claude") then
        M.fix_keys(ev.buf)
      end
    end,
  })

  -- track focus so OS toasts only fire when you've tabbed away from nvim
  local fg = vim.api.nvim_create_augroup("claude-focus", { clear = true })
  vim.api.nvim_create_autocmd("FocusGained", { group = fg, callback = function() M._focused = true end })
  vim.api.nvim_create_autocmd("FocusLost", { group = fg, callback = function() M._focused = false end })

  -- background watcher: notify when a chat finishes, drive the statusline
  vim.fn.timer_start(2000, function()
    M._poll()
  end, { ["repeat"] = -1 })

  local map = vim.keymap.set
  map("n", "<leader>ai", M.new, { desc = "Cl[a]ude: new chat" })
  map("n", "<leader>an", M.new, { desc = "Cl[a]ude: new chat (alias)" })
  map("n", "<leader>ar", M.rename, { desc = "Cl[a]ude: [r]ename chat" })
  map("n", "<leader>as", M.sessions, { desc = "Cl[a]ude: all [s]essions" })
  map("n", "<leader>al", M.live, { desc = "Cl[a]ude: [l]ive chats" })
  map("n", "<leader>a/", M.search, { desc = "Cl[a]ude: search history" })
  map("n", "<leader>af", M.send_file, { desc = "Cl[a]ude: send @[f]ile" })
  map("x", "<leader>av", M.send_selection, { desc = "Cl[a]ude: send selection" })
  map("n", "<leader>ad", M.send_diagnostics, { desc = "Cl[a]ude: send [d]iagnostics" })
  map("n", "<leader>ap", M.speak_smart, { desc = "Cl[a]ude: s[p]eak (reply / file)" })
  map("x", "<leader>ap", M.speak_selection, { desc = "Cl[a]ude: s[p]eak selection" })
  map("n", "<leader>aq", M.stop_speak, { desc = "Cl[a]ude: stop speaking ([q]uiet)" })
  map("n", "<leader>aw", M.dictate, { desc = "Cl[a]ude: dictate / push-to-talk ([w]rite)" })
  map("n", "<leader>ag", M.delegate, { desc = "Cl[a]ude: dele[g]ate a voice task (file)" })
  map("x", "<leader>ag", M.delegate_visual, { desc = "Cl[a]ude: dele[g]ate a voice task (selection)" })
  map("n", "<leader>aj", M.tasks, { desc = "Cl[a]ude: delegated tasks ([j]obs)" })

  vim.api.nvim_create_user_command("ClaudePrune", function()
    M.prune()
  end, { desc = "Bulk-delete old/empty Claude sessions" })
end

return M
