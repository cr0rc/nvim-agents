--- Default configuration.
local M = {}

---@class nvim_agents.Agent
---@field cmd string|string[] command to run (a string goes through 'shell')
---@field args? string[] default arguments appended when launching the agent
---@field resume_args? string[]|false extra arguments for the picker's resume action
---@field has_session? fun(cwd: string): boolean checks for resumable history
---@field key? string|false normal-mode shortcut to launch, focus or hide it
---@field cwd? string working directory (default: Neovim's current directory)
---@field env? table<string, string> extra environment variables
---@field position? "right"|"left"|"bottom"|"top"|"float"
---@field size? number fraction of the editor (0-1), or columns/rows

M.defaults = {
  -- Registered agents. Set one to false to remove it, or add your own.
  ---@type table<string, nvim_agents.Agent|string|false>
  agents = {
    claude = { cmd = "claude", key = "<leader>ac", resume_args = { "--continue" } },
    codex = { cmd = "codex", key = "<leader>ax", resume_args = { "resume", "--last" } },
    opencode = { cmd = "opencode", key = "<leader>ao", resume_args = { "--continue" } },
    gemini = { cmd = "gemini", key = "<leader>ag", resume_args = { "--resume", "latest" } },
    aider = { cmd = "aider", resume_args = { "--restore-chat-history" } },
    copilot = { cmd = "copilot", resume_args = { "--continue" } },
    cursor = { cmd = "cursor-agent", resume_args = { "resume" } },
    pi = {
      cmd = "pi",
      resume_args = { "--continue" },
      -- The embedded PTY cannot display the outer terminal's inline image protocol.
      env = { PI_IMAGE_PROTOCOL = "none" },
    },
  },

  -- Terminal window; every agent can override these.
  terminal = { position = "right", size = 0.4 },

  -- Set any key (or the whole table) to false to disable it.
  keys = {
    pick = "<leader>aa",
    changes = "<leader>al",
    next = "<leader>an",
    prev = "<leader>ap",
    diff = "<leader>ad",
    hide = "<C-q>", -- inside the agent terminal
    grow = "<F8>",
    shrink = "<F7>",
    fullscreen = "<F9>",
  },

  track = {
    enable = true,
    max_file_size = 1024 * 1024, -- skip larger untracked files (bytes)
    max_untracked = 20000, -- refuse to track folders with more untracked files
    timeout = 10000, -- per Git command, in ms
  },

  -- Reload unmodified buffers while an agent is running.
  auto_reload = true,
}

M.options = vim.deepcopy(M.defaults)

function M.setup(user)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), user or {})
  M.options.keys = M.options.keys or {}
end

return M
