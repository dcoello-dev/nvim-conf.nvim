-- A small, reusable wrapper over Snacks.picker for the recurring shape
-- "list items → rich preview → act on selection". It's the pattern behind the
-- Claude session browser (ext/claude.lua) and the intended seed for an argos
-- artefact/diff viewer: point it at any items with a render function and you
-- get the same picker UX for free.
--
-- Example (argos) — list requirement artefacts with a rendered preview:
--
--   require("ext.data_picker").pick({
--     title = "argos requirements",
--     items = function()                    -- finder: gather your items
--       return collect_reqs()               -- each item is any table you like
--     end,
--     format = function(it)                 -- how each row looks
--       return { { it.id .. "  ", "Identifier" }, { it.title } }
--     end,
--     render = function(it)                 -- preview body (markdown by default)
--       return diff_lines(it)               -- e.g. the artefact, a diff, a trace
--     end,
--     ft = "diff",                          -- preview filetype (optional)
--     confirm = function(it)                -- on <CR>
--       vim.cmd("edit " .. it.file)
--     end,
--   })
--
-- The Claude pickers add live markers, delete/yank actions and a refresh
-- timer on top of this same call — see ext/claude.lua for a worked example.

local M = {}

--- opts:
---   title    string
---   items    list | fun():list             static items, or a finder function
---   format   fun(item): segments           optional row renderer (snacks format)
---   render   fun(item): string[]           optional preview body…
---   ft       string                        …rendered with this filetype (default "markdown")
---   preview  fun(ctx)                       …or a full custom preview (overrides render)
---   confirm  fun(item)                      on <CR>; the picker is closed first
---   actions  table<string, fun(picker)>    extra named actions (bind them via `win`)
---   win      table                         key bindings and window opts, passed through
---   on_close fun()                          teardown hook
---@return table picker
function M.pick(opts)
  local conf = {
    title = opts.title,
    format = opts.format or function(item)
      return { { tostring(item.label or item.text or "?") } }
    end,
    actions = opts.actions,
    win = opts.win,
    on_close = opts.on_close,
  }

  if type(opts.items) == "function" then
    conf.finder = opts.items
  else
    conf.items = opts.items
  end

  if opts.preview then
    conf.preview = opts.preview
  elseif opts.render then
    conf.preview = function(ctx)
      ctx.preview:reset()
      ctx.preview:set_lines(opts.render(ctx.item))
      ctx.preview:highlight({ ft = opts.ft or "markdown" })
      return true
    end
  end

  if opts.confirm then
    conf.confirm = function(picker, item)
      picker:close()
      if item then
        opts.confirm(item)
      end
    end
  end

  return Snacks.picker.pick(conf)
end

return M
