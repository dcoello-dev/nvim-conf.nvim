-- Claude Code integration: drive the `claude` CLI from Neovim (uses your
-- Max subscription via the CLI — no API keys).
--
--   <leader>ai  toggle a Claude panel in the current project (like lazygit)
--   <leader>ac  continue the most recent conversation here
--   <leader>as  fuzzy-pick ANY session across ALL projects, with a transcript
--               preview; resume the chosen one in its own cwd. Sessions that
--               are running right now are marked and protected (see below).
--   <leader>al  the "live" view: Claude panels open in THIS nvim (◉, jump to
--               them) plus sessions running elsewhere e.g. tmux (●, fork-safe).
--
-- A session is one append-only JSONL transcript under ~/.claude/projects. Two
-- `claude` processes writing the same transcript corrupt it, so resuming a
-- live session focuses the existing panel (if it's here) or offers a
-- --fork-session copy (if it's running elsewhere) instead of duplicating it.
--
-- Listing/rendering/detection are plain Lua (no plugin deps) — the same shape
-- a future argos viewer would reuse. Snacks is only touched in the actions.

local M = {}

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
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "terminal" then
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

  -- assign live status walking newest-first so the cwd budget lands on the
  -- most recently touched sessions of each active project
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

local function claude_win()
  return { position = "right", width = 0.45, wo = { winbar = "" } }
end

local function open_terminal(cmd, cwd)
  return Snacks.terminal.open(cmd, { cwd = cwd or vim.fn.getcwd(), win = claude_win() })
end

-- Jump to a buffer's window (any tab), or re-show it in a right split.
local function focus_buf(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local wins = vim.fn.win_findbuf(buf)
  if #wins > 0 then
    vim.api.nvim_set_current_win(wins[1])
  else
    vim.cmd("vertical sbuffer " .. buf)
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

function M.toggle()
  Snacks.terminal.toggle("claude", { cwd = vim.fn.getcwd(), win = claude_win() })
end

function M.continue()
  open_terminal({ "claude", "--continue" })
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
      return open_terminal({ "claude", "--resume", item.id, "--fork-session" }, item.cwd)
    end
  end
  open_terminal({ "claude", "--resume", item.id }, item.cwd)
end

-- The "what's live right now" view: panels in this nvim + sessions running
-- elsewhere. Pick a panel to jump to it; pick an external one to fork it.
function M.live()
  local items = {}
  for _, b in ipairs(M.open_buffers()) do
    items[#items + 1] = {
      kind = "nvim",
      buf = b.buf,
      id = b.id,
      project = b.project,
      label = b.id and ("resume " .. b.id:sub(1, 8)) or "panel",
      text = "nvim " .. b.project,
    }
  end
  for _, s in ipairs(M.list_sessions()) do
    if s.live == "ext" then
      items[#items + 1] = {
        kind = "ext",
        id = s.id,
        cwd = s.cwd,
        project = s.project,
        live = "ext",
        msg = s.msg,
        text = "live " .. s.project .. " " .. s.msg,
      }
    end
  end
  if #items == 0 then
    return vim.notify(
      "Nothing live. Open a Claude panel with <leader>ai, or resume one with <leader>as.",
      vim.log.levels.INFO,
      { title = "Claude" }
    )
  end
  Snacks.picker.pick({
    title = "Live Claude",
    items = items,
    format = function(item)
      if item.kind == "nvim" then
        return {
          { "◉ here ", "DiagnosticOk" },
          { ("%-15s"):format(item.project), "SnacksPickerDirectory" },
          { " " .. item.label, "SnacksPickerComment" },
        }
      end
      return {
        { "● live ", "DiagnosticWarn" },
        { ("%-15s"):format(item.project), "SnacksPickerDirectory" },
        { " " },
        { (item.msg or ""):sub(1, 60), "SnacksPickerLabel" },
      }
    end,
    confirm = function(picker, item)
      picker:close()
      if item.kind == "nvim" then
        focus_buf(item.buf)
      else
        M.resume(item)
      end
    end,
  })
end

-- Fuzzy-pick across all sessions, preview the transcript, resume on <CR>.
function M.sessions()
  Snacks.picker.pick({
    title = "Claude sessions",
    items = M.list_sessions(),
    format = function(item)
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
    end,
    preview = function(ctx)
      ctx.preview:reset()
      ctx.preview:set_lines(M.render(ctx.item))
      ctx.preview:highlight({ ft = "markdown" })
      ctx.preview:set_title(ctx.item.project .. " / " .. ctx.item.id:sub(1, 8))
      return true
    end,
    confirm = function(picker, item)
      picker:close()
      if item then
        M.resume(item)
      end
    end,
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

  local map = vim.keymap.set
  map("n", "<leader>ai", M.toggle, { desc = "Cl[a]ude: toggle panel" })
  map("n", "<leader>ac", M.continue, { desc = "Cl[a]ude: [c]ontinue last" })
  map("n", "<leader>as", M.sessions, { desc = "Cl[a]ude: all [s]essions" })
  map("n", "<leader>al", M.live, { desc = "Cl[a]ude: [l]ive sessions" })
end

return M
