--- Agent sessions: one terminal per agent and working directory.
local async = require("nvim-agents.async")
local config = require("nvim-agents.config")
local track = require("nvim-agents.track")

local M = {}
local uv = vim.uv

local MAX_ENDED = 5 -- finished sessions kept so their changes can be reviewed

---@class nvim_agents.Session
---@field name string
---@field agent nvim_agents.Agent
---@field cmd string|string[] command passed to the terminal job
---@field cwd string
---@field state "starting"|"running"|"ended"
---@field started integer
---@field buf? integer
---@field placement? table window configuration saved when hidden
---@field job? integer
---@field tracker? nvim_agents.Tracker

---@type nvim_agents.Session[] oldest first
M.sessions = {}
---@type nvim_agents.Session? last one used
M.active = nil

local function notify(msg, level)
  vim.notify("nvim-agents: " .. msg, level or vim.log.levels.INFO)
end

------------------------------------------------------------ windows
local function window_of(session)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if session.buf and vim.api.nvim_win_get_buf(win) == session.buf then
      return win
    end
  end
end

local function is_float(win)
  return vim.api.nvim_win_get_config(win).relative ~= ""
end

-- winlayout() records the live split direction, including manual window moves.
local function split_placement(win, node, outer)
  if node[1] == "leaf" then return end
  local children = node[2]
  for i, child in ipairs(children) do
    if child[1] == "leaf" and child[2] == win then
      local first = i == 1
      local sibling = children[first and 2 or i - 1]
      local anchor = -1
      if not (outer and (first or i == #children)) then
        while sibling[1] ~= "leaf" do sibling = sibling[2][1] end
        anchor = sibling[2]
      end
      if node[1] == "row" then
        return { split = first and "left" or "right", win = anchor, width = vim.api.nvim_win_get_width(win) }
      end
      return { split = first and "above" or "below", win = anchor, height = vim.api.nvim_win_get_height(win) }
    end
    local placement = split_placement(win, child, false)
    if placement then return placement end
  end
end

local function default_placement(session)
  local position = session.agent.position or config.options.terminal.position
  local size = session.agent.size or config.options.terminal.size
  local function cells(total)
    return math.max(1, math.floor(size <= 1 and total * size or math.min(size, total)))
  end
  local opts
  if position == "float" then
    -- a float needs more room than a split
    local scale = size <= 1 and math.max(size, 0.8) or 0.8
    local width, height = math.floor(vim.o.columns * scale), math.floor(vim.o.lines * scale)
    opts = {
      relative = "editor",
      width = width,
      height = height,
      col = math.floor((vim.o.columns - width) / 2),
      row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
      border = "rounded",
      title = " " .. session.name .. " ",
    }
  elseif position == "left" or position == "right" then
    opts = { split = position, win = -1, width = cells(vim.o.columns) }
  else
    opts =
      { split = position == "top" and "above" or "below", win = -1, height = cells(vim.o.lines) }
  end
  return opts
end

local function show(session)
  local opts = vim.deepcopy(session.placement)
  if opts and opts.win and opts.win > 0 and (not vim.api.nvim_win_is_valid(opts.win)
    or vim.api.nvim_win_get_tabpage(opts.win) ~= vim.api.nvim_get_current_tabpage()) then
    if opts.split then opts.win = -1 else opts = nil end
  end
  opts = opts or default_placement(session)
  local win = vim.api.nvim_open_win(session.buf, true, opts)
  for name, value in pairs({
    number = false,
    relativenumber = false,
    signcolumn = "no",
    winfixbuf = true, -- jumps must not replace the terminal
    winfixwidth = opts.width ~= nil,
    winfixheight = opts.height ~= nil,
  }) do
    vim.api.nvim_set_option_value(name, value, { win = win, scope = "local" })
  end
end

local function hide(win, session)
  if not vim.api.nvim_win_is_valid(win) then return end
  local origin = vim.w[win].nvim_agents_origin
  local buf = vim.api.nvim_win_get_buf(win)
  if session and not origin then
    local placement = is_float(win) and vim.api.nvim_win_get_config(win)
      or split_placement(win, vim.fn.winlayout(), true)
    session.placement = placement
  end
  if not pcall(vim.api.nvim_win_close, win, true) then
    -- the last window cannot be closed
    vim.wo[win].winfixbuf = false
    vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(true, false))
  end
  if origin and vim.api.nvim_win_is_valid(origin) and vim.api.nvim_win_get_buf(origin) == buf then
    hide(origin, session)
  end
end

local function full_size()
  return { relative = "editor", row = 0, col = 0, width = vim.o.columns,
    height = math.max(1, vim.o.lines - vim.o.cmdheight), border = "none" }
end

local function fullscreen(session)
  local win = vim.api.nvim_get_current_win()
  local origin = vim.w[win].nvim_agents_origin
  if origin then
    vim.api.nvim_win_close(win, true)
    if vim.api.nvim_win_is_valid(origin) then vim.api.nvim_set_current_win(origin) end
    return
  end
  -- Leave the split in the layout but display the PTY only in the full-size
  -- window, so its rows and columns match the agent's visible viewport.
  local placeholder = vim.api.nvim_create_buf(false, true)
  vim.bo[placeholder].bufhidden = "wipe"
  local opts = full_size()
  opts.style = "minimal"
  local full = vim.api.nvim_open_win(session.buf, true, opts)
  vim.w[full].nvim_agents_origin = win
  vim.wo[win].winfixbuf = false
  vim.api.nvim_win_set_buf(win, placeholder)
  vim.wo[full].winfixbuf = true
  local resize = vim.api.nvim_create_autocmd("VimResized", {
    callback = function() vim.api.nvim_win_set_config(full, full_size()) end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(full), once = true,
    callback = function()
      vim.api.nvim_del_autocmd(resize)
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == placeholder
        and vim.api.nvim_buf_is_valid(session.buf) then
        vim.api.nvim_win_set_buf(win, session.buf)
        vim.wo[win].winfixbuf = true
      end
    end,
  })
end

local function resize(session, direction)
  local win = vim.api.nvim_get_current_win()
  if vim.w[win].nvim_agents_origin then return end
  local function adjust(size, limit)
    return math.max(1, math.min(limit, size + direction * math.max(1, math.floor(limit / 10))))
  end
  local width = vim.api.nvim_win_get_width(win)
  local height = vim.api.nvim_win_get_height(win)
  if is_float(win) then
    width = adjust(width, vim.o.columns - 2)
    height = adjust(height, vim.o.lines - 2)
    vim.api.nvim_win_set_config(win, {
      relative = "editor", width = width, height = height,
      col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
      row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
    })
  else
    local placement = split_placement(win, vim.fn.winlayout(), true)
    if placement and placement.width then
      vim.api.nvim_win_set_width(win, adjust(width, vim.o.columns))
    else
      vim.api.nvim_win_set_height(win, adjust(height, vim.o.lines))
    end
  end
end

--- Hide floating agent windows, which would cover a file being opened.
function M.hide_floats()
  for _, session in ipairs(M.sessions) do
    local win = window_of(session)
    if win and is_float(win) then
      hide(win, session)
    end
  end
end

------------------------------------------------------------ auto reload
local timer

local function reload_buffers()
  if vim.fn.getcmdwintype() ~= "" or vim.api.nvim_get_mode().mode:sub(1, 1) == "c" then
    return
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local autoread = vim.bo[buf].autoread -- nil when only set globally
    if autoread == nil then
      autoread = vim.go.autoread
    end
    if
      vim.api.nvim_buf_is_loaded(buf)
      and vim.bo[buf].buftype == ""
      and not vim.bo[buf].modified
      and autoread
      and uv.fs_stat(vim.api.nvim_buf_get_name(buf))
    then
      vim.cmd("silent! checktime " .. buf)
    end
  end
end

local function update_timer()
  local running = vim.iter(M.sessions):any(function(s)
    return s.state == "running"
  end)
  if running and config.options.auto_reload and not timer then
    timer = assert(uv.new_timer())
    timer:start(1000, 1000, vim.schedule_wrap(reload_buffers))
  elseif timer and not (running and config.options.auto_reload) then
    timer:close()
    timer = nil
  end
end

M.reload_buffers = reload_buffers
M.update_timer = update_timer

------------------------------------------------------------ lifecycle
local function forget(session)
  for i, s in ipairs(M.sessions) do
    if s == session then
      table.remove(M.sessions, i)
      break
    end
  end
  if M.active == session then
    M.active = nil
  end
  if session.tracker then
    track.dispose(session.tracker)
  end
end

local function on_exit(session, code)
  session.state = "ended"
  update_timer()
  reload_buffers()
  if session.buf and vim.api.nvim_buf_is_valid(session.buf) then
    if code == 0 then
      for _, win in ipairs(vim.fn.win_findbuf(session.buf)) do
        hide(win)
      end
      vim.api.nvim_buf_delete(session.buf, { force = true })
    else
      -- keep the output on screen: it usually says what went wrong
      notify(("%s exited with code %d"):format(session.name, code), vim.log.levels.WARN)
    end
  end
  if not session.tracker then
    return forget(session)
  end
  async.run(function()
    local ok, err = pcall(track.finish, session.tracker)
    if not ok then
      notify("could not record the changes of " .. session.name .. ": " .. err, vim.log.levels.WARN)
    end
    if not ok or vim.deep_equal(session.tracker.base, session.tracker.final) then
      return forget(session)
    end
    local ended = vim.tbl_filter(function(s)
      return s.state == "ended"
    end, M.sessions)
    for i = 1, #ended - MAX_ENDED do
      forget(ended[i])
    end
  end)
end

local function launch(session)
  local agent = session.agent
  session.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[session.buf].bufhidden = "hide"
  show(session)
  local opts = {
    cwd = session.cwd,
    env = agent.env,
    on_exit = vim.schedule_wrap(function(_, code)
      if vim.v.exiting == vim.NIL then
        on_exit(session, code)
      end
    end),
  }
  if session.name == "codex" then
    -- Codex checks for the presence of Kitty and WezTerm variables even when
    -- TERM_PROGRAM identifies another terminal. Empty strings still enable graphics.
    local env = vim.fn.environ()
    for _, key in ipairs({
      "KITTY_WINDOW_ID", "WEZTERM_EXECUTABLE", "WEZTERM_VERSION", "TERM_PROGRAM_VERSION",
      -- Let jobstart set up its normal Neovim child environment.
      "NVIM", "NVIM_LISTEN_ADDRESS", "NVIM_LOG_FILE", "VIM", "VIMRUNTIME",
    }) do
      env[key] = nil
    end
    env.TERM_PROGRAM = "nvim"
    env.TERM = "xterm-256color"
    opts.clear_env = true
    opts.env = vim.tbl_extend("force", env, agent.env or {})
  end
  local ok, job
  if vim.fn.has("nvim-0.11") == 1 then
    opts.term = true
    ok, job = pcall(vim.fn.jobstart, session.cmd, opts)
  else
    ---@diagnostic disable-next-line: deprecated
    ok, job = pcall(vim.fn.termopen, session.cmd, opts)
  end
  if not ok or job <= 0 then
    vim.api.nvim_buf_delete(session.buf, { force = true })
    forget(session)
    return notify(("could not start %s: %s"):format(session.name, job), vim.log.levels.ERROR)
  end
  session.job = job
  session.state = "running"
  vim.bo[session.buf].filetype = "nvim-agents"
  vim.b[session.buf].nvim_agents_name = session.name
  local key = config.options.keys.hide
  if key then
    vim.keymap.set({ "n", "t" }, key, function()
      M.active = session
      hide(vim.api.nvim_get_current_win(), session)
    end, { buffer = session.buf, desc = "Hide agent" })
  end
  for action, callback in pairs({
    grow = function() resize(session, 1) end,
    shrink = function() resize(session, -1) end,
    fullscreen = function() fullscreen(session) end,
  }) do
    local lhs = config.options.keys[action]
    if lhs then
      vim.keymap.set({ "n", "t" }, lhs, callback, { buffer = session.buf, desc = "Agent terminal: " .. action })
    end
  end
  update_timer()
  vim.cmd.startinsert()
end

local function start(name, agent, cwd, args)
  local cmd = agent.cmd
  local launch_args = vim.list_extend(vim.list_slice(agent.args or {}), args or {})
  if #launch_args > 0 then
    if type(cmd) == "table" then
      cmd = vim.list_extend(vim.list_slice(cmd), launch_args)
    else
      for _, arg in ipairs(launch_args) do
        cmd = cmd .. " " .. vim.fn.shellescape(arg)
      end
    end
  end
  local program = type(cmd) == "table" and cmd[1] or cmd:match("^%s*(%S+)")
  if program and program:find("/") and not program:match("^[/~]") and not program:match("^%a:/") then
    program = cwd .. "/" .. program
    if type(cmd) == "table" then
      cmd = vim.deepcopy(cmd)
      cmd[1] = program
    end
  end
  -- skip commands using shell syntax, such as "FOO=1 agent" or quoted paths
  if program and program:match("^[%w%._/~+-]+$") and vim.fn.executable(program) == 0 then
    return notify(("%s: command not found: %s"):format(name, program), vim.log.levels.ERROR)
  end
  local session = { name = name, agent = agent, cwd = cwd, state = "starting", started = os.time() }
  session.cmd = cmd
  table.insert(M.sessions, session)
  M.active = session
  if not config.options.track.enable then
    return launch(session)
  end
  async.run(function()
    local tracker = track.new()
    -- the agent must not start before the first snapshot is complete
    local ok, err = pcall(track.start, tracker, cwd)
    if ok then
      session.tracker = tracker
    else
      track.dispose(tracker)
      notify(("changes by %s are not tracked: %s"):format(name, err), vim.log.levels.WARN)
    end
    launch(session)
  end)
end

function M.working_dir(agent)
  local dir = vim.fn.fnamemodify(vim.fn.expand(agent.cwd or vim.fn.getcwd()), ":p")
  return uv.fs_realpath(dir), dir
end

local function focus(session, win)
  if win then
    vim.api.nvim_set_current_win(win)
  else
    show(session)
  end
  vim.cmd.startinsert()
end

--- Return to the same terminal even if the working directory has changed.
function M.reopen(session)
  session = session or M.active
  if not session or session.state ~= "running" then
    return notify("no last running agent to reopen")
  end
  focus(session, window_of(session))
end

--- Launch an agent, focus it when it is running, or hide it when it has focus.
---@param name string
function M.toggle(name, args)
  local agent = config.options.agents[name]
  if not agent then
    return notify("unknown agent: " .. name, vim.log.levels.ERROR)
  end
  local cwd, dir = M.working_dir(agent)
  if not cwd then
    return notify("no such directory: " .. dir, vim.log.levels.ERROR)
  end
  for _, session in ipairs(M.sessions) do
    if session.name == name and session.cwd == cwd then
      if args and #args > 0 and session.state ~= "ended" then
        return notify(name .. " already has a terminal here. Exit it before launching with arguments.")
      end
      if session.state == "starting" then
        return
      elseif session.state == "running" then
        M.active = session
        local win = window_of(session)
        if win and win == vim.api.nvim_get_current_win() then
          return hide(win, session)
        end
        return focus(session, win)
      elseif session.buf and vim.api.nvim_buf_is_valid(session.buf) then
        vim.api.nvim_buf_delete(session.buf, { force = true }) -- output of a failed run
      end
    end
  end
  start(name, agent, cwd, args)
end

--- The session whose changes a command should show.
---@param name? string
---@return nvim_agents.Session?
function M.current(name)
  local cwd = uv.fs_realpath(vim.fn.getcwd()) or ""
  local buf = vim.api.nvim_get_current_buf()
  local best, best_score
  for i, s in ipairs(M.sessions) do
    if
      s.tracker
      and s.state ~= "starting"
      and (not name or s.name == name)
      and (name or s.buf == buf or track.covers(s.tracker, cwd))
    then
      -- terminal in focus, then this project, then last used, then newest
      local score = (s.buf == buf and 4e6 or 0)
        + (track.covers(s.tracker, cwd) and 2e6 or 0)
        + (s == M.active and 1e6 or 0)
        + i
      if not best or score > best_score then
        best, best_score = s, score
      end
    end
  end
  return best
end

return M
