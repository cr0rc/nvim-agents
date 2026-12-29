--- nvim-agents: launch coding agents in a terminal and go to what they changed.
---
--- Usage:
---   require("nvim-agents").setup({ agents = { claude = { cmd = "claude" } } })
local async = require("nvim-agents.async")
local changes = require("nvim-agents.changes")
local config = require("nvim-agents.config")
local terminal = require("nvim-agents.terminal")
local track = require("nvim-agents.track")

local M = {}

---@type table<string, string> agent name -> mapped key
local agent_keys = {}
---@type string[]
local command_keys = {}

local function names()
  local out = {}
  for name, agent in pairs(config.options.agents) do
    if agent then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

------------------------------------------------------------ public API
--- Register an agent, or replace one with the same name.
---@param name string
---@param agent nvim_agents.Agent|string
function M.register(name, agent)
  if type(agent) == "string" then
    agent = { cmd = agent }
  end
  local cmd = type(agent) == "table" and agent.cmd
  local valid = type(cmd) == "string" and cmd ~= "" or type(cmd) == "table" and cmd[1] ~= nil
  if not valid or name:find("%s") then
    error(("nvim-agents: agent %q needs a cmd, and a name without spaces"):format(name))
  end
  M.unregister(name)
  config.options.agents[name] = agent
  if agent.key then
    vim.keymap.set("n", agent.key, function()
      M.toggle(name)
    end, { desc = "Agent: " .. name })
    agent_keys[name] = agent.key
  end
end

--- Remove an agent and its shortcut. A running terminal is left alone.
function M.unregister(name)
  config.options.agents[name] = nil
  if agent_keys[name] then
    pcall(vim.keymap.del, "n", agent_keys[name])
    agent_keys[name] = nil
  end
end

--- Launch, focus or hide an agent.
function M.toggle(name, args)
  terminal.toggle(name, args)
end

--- Continue a live terminal or the CLI's saved session for this directory.
function M.resume()
  local agents = config.options.agents
  local function local_session(s)
    return s and s.state ~= "ended" and agents[s.name]
      and s.cwd == terminal.working_dir(agents[s.name])
  end
  local session = terminal.active
  if not local_session(session) then
    session = nil
    for i = #terminal.sessions, 1, -1 do
      if local_session(terminal.sessions[i]) then
        session = terminal.sessions[i]
        break
      end
    end
  end
  if session then
    if session.state == "running" then terminal.reopen(session) end
    return
  end
  async.run(function()
    local choices = {}
    local history = require("nvim-agents.history")
    for _, name in ipairs(names()) do
      local agent = agents[name]
      if agent.resume_args and history.exists(name, agent, terminal.working_dir(agent)) then
        choices[#choices + 1] = name
      end
    end
    local function resume(name)
      if name then M.toggle(name, agents[name].resume_args) end
    end
    if #choices == 0 then
      vim.notify("nvim-agents: no saved session found for this directory")
    elseif #choices == 1 then
      resume(choices[1])
    else
      vim.ui.select(choices, { prompt = "Resume last session with" }, resume)
    end
  end)
end

--- Choose an agent to launch.
function M.pick()
  local items = {}
  for _, name in ipairs(names()) do
    local agent = config.options.agents[name]
    local cwd = terminal.working_dir(agent)
    local label = name
    for _, s in ipairs(terminal.sessions) do
      if s.name == name and s.cwd == cwd and s.state ~= "ended" then
        label = name .. " (" .. s.state .. ")"
        break
      end
    end
    items[#items + 1] = { name = name, label = label, resume_args = label == name and agent.resume_args }
  end
  vim.ui.select(items, {
    prompt = "Agent",
    format_item = function(item)
      return item.label
    end,
  }, function(item)
    if not item then
      return
    end
    if not item.resume_args then
      return M.toggle(item.name)
    end
    async.run(function()
      local agent = config.options.agents[item.name]
      if not agent then return end
      local cwd = terminal.working_dir(agent)
      local history = require("nvim-agents.history")
      if not history.exists(item.name, agent, cwd) then
        return M.toggle(item.name)
      end
      vim.ui.select({ "Start agent", "Resume last session" }, { prompt = item.name }, function(_, index)
        if index then
          M.toggle(item.name, index == 2 and item.resume_args or nil)
        end
      end)
    end)
  end)
end

--- List the changes of an agent. Without a name: the session of this project
--- used last. With opts.pick: choose a session, including finished ones.
---@param name? string
---@param opts? { pick?: boolean }
function M.changes(name, opts)
  if not (opts and opts.pick) then
    return changes.list(terminal.current(name))
  end
  local sessions = vim.tbl_filter(function(s)
    return s.tracker and s.state ~= "starting" and (not name or s.name == name)
  end, terminal.sessions)
  if #sessions == 0 then
    return changes.list(nil)
  end
  vim.ui.select(sessions, {
    prompt = "Agent session",
    format_item = function(s)
      local dir = vim.fn.fnamemodify(s.cwd, ":~")
      return ("%s  %s  %s  %s"):format(s.name, os.date("%H:%M", s.started), s.state, dir)
    end,
  }, function(s)
    if s then
      changes.list(s)
    end
  end)
end

function M.next(name)
  changes.jump(terminal.current(name), 1)
end

function M.prev(name)
  changes.jump(terminal.current(name), -1)
end

--- Diff the current file, or everything with opts.all.
---@param name? string
---@param opts? { all?: boolean }
function M.diff(name, opts)
  changes[opts and opts.all and "diff_all" or "diff_file"](terminal.current(name))
end

--- Mark the changes so far as reviewed.
function M.reset(name)
  changes.reset(terminal.current(name))
end

------------------------------------------------------------ setup
local function setup_commands()
  local function command(suffix, desc, fn, bang)
    vim.api.nvim_create_user_command("NvimAgents" .. suffix, function(o)
      fn(o.fargs[1], o.bang, vim.list_slice(o.fargs, 2))
    end, {
      nargs = suffix == "" and "*" or "?",
      bang = bang or false,
      desc = desc,
      complete = function(lead, line, pos)
        if suffix == "" and line:sub(1, pos):match("NvimAgents%s+%S+%s") then
          return {}
        end
        return vim.tbl_filter(function(name)
          return vim.startswith(name, lead)
        end, names())
      end,
    })
  end
  command("", "Launch, focus or hide an agent", function(name, _, args)
    if name then
      M.toggle(name, args)
    else
      M.pick()
    end
  end)
  vim.api.nvim_create_user_command("NvimAgentsReopen", function() terminal.reopen() end, { desc = "Reopen last agent" })
  vim.api.nvim_create_user_command("NvimAgentsResume", M.resume, { desc = "Resume last session" })
  command("Changes", "List agent changes (! to choose a session)", function(name, bang)
    M.changes(name, { pick = bang })
  end, true)
  command("Next", "Go to the next agent change", M.next)
  command("Prev", "Go to the previous agent change", M.prev)
  command(
    "Diff",
    "Diff this file with its state before the agent (! for all files)",
    function(name, bang)
      M.diff(name, { all = bang })
    end,
    true
  )
  command("Reset", "Mark agent changes as reviewed", M.reset)
end

--- Watch saves, so that the user's own edits are not reported as the agent's.
local function setup_autocmds()
  local group = vim.api.nvim_create_augroup("NvimAgents", { clear = true })
  local before = {}

  local function read(path)
    local f = io.open(path, "rb")
    if f then
      local content = f:read("*a")
      f:close()
      return content
    end
  end

  local function trackers(path)
    return vim
      .iter(terminal.sessions)
      :filter(function(s)
        return s.state == "running" and s.tracker and track.covers(s.tracker, path)
      end)
      :map(function(s)
        return s.tracker
      end)
      :totable()
  end

  --- Real path, also for a file that does not exist yet.
  local function real(path)
    local dir = vim.uv.fs_realpath(vim.fs.dirname(path))
    return vim.uv.fs_realpath(path) or (dir and dir .. "/" .. vim.fs.basename(path))
  end

  vim.api.nvim_create_autocmd("BufWritePre", {
    group = group,
    callback = function(ev)
      local path = #terminal.sessions > 0 and real(ev.match)
      if path and #trackers(path) > 0 then
        before[path] = { content = read(path) }
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(ev)
      local path = next(before) and real(ev.match)
      local old = path and before[path]
      if not old then
        return
      end
      before[path] = nil
      local after = read(path)
      for _, tracker in ipairs(after and trackers(path) or {}) do
        async.run(function()
          track.absorb(tracker, path, old.content, after)
        end)
      end
    end,
  })
end

---@param user? table see :help nvim-agents-config
function M.setup(user)
  if vim.fn.has("nvim-0.10") == 0 then
    return vim.notify("nvim-agents needs Neovim 0.10 or newer", vim.log.levels.ERROR)
  end
  for name in pairs(vim.deepcopy(agent_keys)) do
    M.unregister(name)
  end
  for _, key in ipairs(command_keys) do
    pcall(vim.keymap.del, "n", key)
  end
  command_keys = {}

  config.setup(user)
  for name, agent in pairs(vim.deepcopy(config.options.agents)) do
    if agent then
      M.register(name, agent)
    end
  end
  for action, spec in pairs({
    pick = { M.pick, "Choose agent" },
    resume = { M.resume, "Resume last session" },
    reopen = { terminal.reopen, "Reopen last agent" },
    changes = { M.changes, "Agent changes" },
    next = { M.next, "Next agent change" },
    prev = { M.prev, "Previous agent change" },
    diff = { M.diff, "Diff file with before agent" },
  }) do
    local key = config.options.keys[action]
    if key then
      vim.keymap.set("n", key, function()
        spec[1]()
      end, { desc = spec[2] })
      command_keys[#command_keys + 1] = key
    end
  end
  setup_commands()
  setup_autocmds()
  terminal.update_timer()
end

return M
