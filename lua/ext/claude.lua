-- Claude Code integration: drive the `claude` CLI from Neovim (uses your
-- Max subscription via the CLI — no API keys). Three entry points:
--   <leader>ai  toggle a Claude panel in the current project (like lazygit)
--   <leader>ac  continue the most recent conversation here
--   <leader>as  fuzzy-pick ANY session across ALL projects, with a transcript
--               preview, and resume the chosen one in its own cwd
--
-- The session list/preview are plain Lua over ~/.claude/projects/*/*.jsonl,
-- so this same shape (glob data files -> parse -> render in a picker/float)
-- is the seed for a future argos viewer. Snacks is only touched in the
-- actions, so list_sessions()/render() are testable headless.

local M = {}

local PROJECTS = vim.fn.expand("~/.claude/projects")

---------------------------------------------------------------------------
-- JSONL parsing helpers (no plugin deps)
---------------------------------------------------------------------------

-- First text block out of a Claude message `content` (string or block list).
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

-- Flatten a message `content` into a readable string for the preview:
-- text blocks verbatim, tool calls/results collapsed to one marker line.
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

-- Read just enough of a session file to label it: its cwd and first real
-- user prompt (skipping command/system injections).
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
-- Public, plugin-free data API (headless-testable)
---------------------------------------------------------------------------

-- Every top-level session across every project, newest first. Subagent
-- transcripts (…/<id>/subagents/*.jsonl) sit one level deeper and are
-- excluded by the two-level glob.
function M.list_sessions()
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
      -- searchable text for the fuzzy matcher
      text = project .. " " .. (msg or ""),
    }
  end
  table.sort(items, function(a, b)
    return a.mtime > b.mtime
  end)
  return items
end

-- Render a session transcript as markdown lines (capped). Used by the
-- preview; also handy on its own.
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
-- Terminal actions (Snacks)
---------------------------------------------------------------------------

-- Let Claude's TUI own keys our global terminal maps would otherwise steal.
function M.fix_keys(buf)
  local opts = { buffer = buf, nowait = true }
  -- single <Esc> must reach Claude (init.lua maps t <Esc> → normal mode)
  vim.keymap.set("t", "<Esc>", "<Esc>", vim.tbl_extend("force", opts, { desc = "Claude: Esc to TUI" }))
  -- explicit escape hatch to Neovim normal mode, since <Esc> no longer does it
  vim.keymap.set("t", "<C-q>", [[<C-\><C-n>]], vim.tbl_extend("force", opts, { desc = "Claude: normal mode" }))
  -- seamless window/tmux navigation out of the Claude pane
  for key, dir in pairs({ h = "Left", j = "Down", k = "Up", l = "Right" }) do
    vim.keymap.set("t", "<C-" .. key .. ">", "<cmd>TmuxNavigate" .. dir .. "<cr>",
      vim.tbl_extend("force", opts, { desc = "Window " .. dir }))
  end
end

local function claude_win()
  return {
    position = "right",
    width = 0.45,
    wo = { winbar = "" },
  }
end

-- Toggle a Claude panel for the current project (reused across toggles, keyed
-- by cmd+cwd — like your <leader>gg lazygit).
function M.toggle()
  Snacks.terminal.toggle("claude", { cwd = vim.fn.getcwd(), win = claude_win() })
end

-- Continue the most recent conversation in this project.
function M.continue()
  Snacks.terminal.open({ "claude", "--continue" }, { cwd = vim.fn.getcwd(), win = claude_win() })
end

-- Resume a specific session in its own project directory.
function M.resume(item)
  Snacks.terminal.open({ "claude", "--resume", item.id }, {
    cwd = item.cwd or vim.fn.getcwd(),
    win = claude_win(),
  })
end

-- Fuzzy-pick across all sessions, preview the transcript, resume on <CR>.
function M.sessions()
  Snacks.picker.pick({
    title = "Claude sessions",
    items = M.list_sessions(),
    format = function(item)
      return {
        { ("%-16s"):format(item.project), "SnacksPickerDirectory" },
        { " " },
        { ("%-9s"):format(item.time_rel), "SnacksPickerComment" },
        { " " },
        { (item.msg):sub(1, 90), "SnacksPickerLabel" },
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
      -- match `claude` in the command part of term://<cwd>//<pid>:<cmd>,
      -- not in the cwd (so ~/.claude/… terminals aren't misdetected)
      if vim.api.nvim_buf_get_name(ev.buf):match("//%d+:.-claude") then
        M.fix_keys(ev.buf)
      end
    end,
  })

  local map = vim.keymap.set
  map("n", "<leader>ai", M.toggle, { desc = "Cl[a]ude: toggle panel" })
  map("n", "<leader>ac", M.continue, { desc = "Cl[a]ude: [c]ontinue last" })
  map("n", "<leader>as", M.sessions, { desc = "Cl[a]ude: all [s]essions" })
end

return M
