--- Commands that go to what an agent changed.
local async = require("nvim-agents.async")
local terminal = require("nvim-agents.terminal")
local track = require("nvim-agents.track")

local M = {}

---@diagnostic disable-next-line: deprecated
local text_diff = vim.text and vim.text.diff or vim.diff

local function notify(msg, level)
  vim.notify("nvim-agents: " .. msg, level or vim.log.levels.INFO)
end

--- Compute the changes of a session, then call `fn` when there are any.
---@param session? nvim_agents.Session
---@param fn fun(changes: nvim_agents.Change[], session: nvim_agents.Session)
local function with_changes(session, fn)
  if not session then
    return notify("no tracked agent session")
  end
  terminal.active = session
  async.run(function()
    local ok, changes = pcall(track.changes, session.tracker)
    if not ok then
      return notify("could not read changes: " .. changes, vim.log.levels.ERROR)
    end
    terminal.reload_buffers()
    if #changes == 0 then
      return notify("no changes by " .. session.name)
    end
    fn(changes, session)
  end)
end

------------------------------------------------------------ windows
--- Go to a window that can show a file, never the terminal or a sidebar.
local function focus_file_window()
  terminal.hide_floats()
  local function usable(win)
    return vim.api.nvim_win_get_config(win).relative == ""
      and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ""
      and not vim.wo[win].winfixbuf
  end
  local wins = vim.api.nvim_tabpage_list_wins(0)
  table.insert(wins, 1, vim.fn.win_getid(vim.fn.winnr("#")))
  table.insert(wins, 1, vim.api.nvim_get_current_win())
  for _, win in ipairs(wins) do
    if win ~= 0 and usable(win) then
      return vim.api.nvim_set_current_win(win)
    end
  end
  vim.api.nvim_open_win(vim.api.nvim_create_buf(true, false), true, { split = "left", win = -1 })
end

local function current_path()
  return vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0))
end

local function open_file(path)
  if current_path() ~= path then
    vim.cmd("hide edit " .. vim.fn.fnameescape(path))
  end
end

local function scratch(buf, lines, name, filetype)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = filetype
  pcall(vim.api.nvim_buf_set_name, buf, ("nvim-agents://%d/%s"):format(buf, name))
  vim.keymap.set("n", "q", "<cmd>tabclose<cr>", { buffer = buf, desc = "Close diff" })
end

local function to_lines(text)
  local lines = vim.split(text, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  return lines
end

------------------------------------------------------------ commands
--- List every change in the quickfix window.
---@param session? nvim_agents.Session
function M.list(session)
  with_changes(session, function(changes, s)
    local items = {}
    for _, c in ipairs(changes) do
      if c.status == "D" then
        items[#items + 1] = { text = "deleted: " .. c.rel, valid = 0 }
      else
        for _, h in ipairs(c.hunks) do
          local prefix = c.status == "A" and "new file " or ""
          items[#items + 1] = {
            filename = c.path,
            lnum = h.lnum,
            text = ("%s+%d -%d  %s"):format(prefix, h.added, h.removed, h.text),
          }
        end
      end
    end
    local title = ("%s: %d changed file%s"):format(s.name, #changes, #changes == 1 and "" or "s")
    vim.fn.setqflist({}, " ", { title = title, items = items })
    terminal.hide_floats()
    vim.cmd("botright copen")
  end)
end

--- Jump to the next (1) or previous (-1) change, across files.
---@param session? nvim_agents.Session
function M.jump(session, direction)
  with_changes(session, function(changes)
    local all, listed = {}, {}
    for _, c in ipairs(changes) do
      if c.status ~= "D" then
        listed[c.path] = true
        for _, h in ipairs(c.hunks) do
          all[#all + 1] = { path = c.path, lnum = h.lnum }
        end
      end
    end
    if #all == 0 then
      return notify("only deleted files; use :NvimAgentsDiff! to see them")
    end
    focus_file_window()
    local path, lnum = current_path(), vim.api.nvim_win_get_cursor(0)[1]
    local target = direction > 0 and 1 or #all -- also where wrapping around ends up
    if listed[path] then
      local first, last = 1, #all
      if direction < 0 then
        first, last = last, first
      end
      for i = first, last, direction do
        local h = all[i]
        local after = h.path > path or (h.path == path and h.lnum > lnum)
        local before = h.path < path or (h.path == path and h.lnum < lnum)
        if direction > 0 and after or direction < 0 and before then
          target = i
          break
        end
      end
    end
    vim.cmd("normal! m'")
    open_file(all[target].path)
    local last_line = vim.api.nvim_buf_line_count(0)
    vim.api.nvim_win_set_cursor(0, { math.min(all[target].lnum, last_line), 0 })
    vim.cmd("normal! ^zvzz")
    vim.api.nvim_echo({ { ("change %d of %d"):format(target, #all) } }, false, {})
  end)
end

--- Compare the current file with its content before the agent changed it.
---@param session? nvim_agents.Session
function M.diff_file(session)
  if vim.bo.buftype ~= "" then
    focus_file_window()
  end
  local path = current_path()
  with_changes(session, function(changes, s)
    for _, c in ipairs(changes) do
      if c.path == path and c.status ~= "D" then
        if c.binary then
          return notify(c.rel .. " is a binary file")
        end
        vim.cmd("tab split")
        open_file(path)
        local filetype, win = vim.bo.filetype, vim.api.nvim_get_current_win()
        if s.state == "ended" then
          local after = vim.api.nvim_create_buf(false, true)
          scratch(after, to_lines(c.new), "after/" .. c.rel, filetype)
          vim.api.nvim_win_set_buf(win, after)
        end
        vim.cmd("diffthis")
        local buf = vim.api.nvim_create_buf(false, true)
        scratch(buf, to_lines(c.old), "before/" .. c.rel, filetype)
        vim.api.nvim_open_win(buf, true, { split = "left", win = win })
        vim.cmd("diffthis")
        return vim.api.nvim_set_current_win(win)
      end
    end
    notify(s.name .. " did not change this file")
  end)
end

--- Show all changes, including deleted files, as one patch.
---@param session? nvim_agents.Session
function M.diff_all(session)
  with_changes(session, function(changes, s)
    local lines = {}
    for _, c in ipairs(changes) do
      vim.list_extend(lines, {
        ("diff --git a/%s b/%s"):format(c.rel, c.rel),
        "--- " .. (c.status == "A" and "/dev/null" or "a/" .. c.rel),
        "+++ " .. (c.status == "D" and "/dev/null" or "b/" .. c.rel),
      })
      if c.binary then
        lines[#lines + 1] = "Binary files differ"
      else
        local patch = text_diff(c.old, c.new, { ctxlen = 3 }) --[[@as string]]
        vim.list_extend(lines, to_lines(patch))
      end
    end
    -- a file name may contain a line break
    lines = vim.tbl_map(function(line)
      return (line:gsub("\n", "\\n"))
    end, lines)
    terminal.hide_floats()
    vim.cmd("tabnew")
    vim.bo.buflisted = false
    scratch(vim.api.nvim_get_current_buf(), lines, s.name .. ".diff", "diff")
  end)
end

--- Accept the changes so far; only later ones will be listed.
---@param session? nvim_agents.Session
function M.reset(session)
  if not session then
    return notify("no tracked agent session")
  end
  async.run(function()
    local ok, err = pcall(track.reset, session.tracker)
    if not ok then
      return notify("could not reset: " .. err, vim.log.levels.ERROR)
    end
    notify("marked changes by " .. session.name .. " as reviewed")
  end)
end

return M
