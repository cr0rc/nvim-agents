# nvim-agents

Launch coding agents (Claude Code, Codex, OpenCode, …) in a Neovim terminal with
one key, then go straight to what they changed. Pure Lua, no plugin dependencies.

## Requirements

- Neovim >= 0.10
- Git, for change tracking (the folder itself need not be a repository)

## Installation

With lazy.nvim, from a local checkout:

```lua
{
  dir = "~/Documents/projects/nvim-plugins/nvim-agents",
  name = "nvim-agents",
  event = "VeryLazy",
  opts = {},
}
```

`setup()` must be called; lazy.nvim does so when `opts` is present.

## Registering agents

These are registered by default: `claude`, `codex`, `opencode`, `gemini`, `aider`,
`copilot`, `cursor` and `pi`. Add, change or remove agents in `setup()`:

```lua
require("nvim-agents").setup({
  agents = {
    claude = { key = "<leader>cl" },             -- change only the shortcut
    resume = { cmd = "claude --resume", key = "<leader>ar" },
    mine = {
      cmd = { "my-agent", "--fast" },
      key = "<leader>am",
      cwd = "~/work",                            -- default: current directory
      env = { MY_MODEL = "large" },
      position = "float",                        -- right, left, top, bottom, float
      size = 0.9,                                -- fraction, or columns/rows
    },
    aider = false,                               -- remove
  },
})
```

Or at any time from Lua:

```lua
require("nvim-agents").register("mine", { cmd = "my-agent", key = "<leader>am" })
```

## Shortcuts and commands

An agent's shortcut launches it, focuses it when it is already open, and hides it
when it has focus. Hiding does not stop the agent. Each working directory gets
its own terminal.

| Key          | Command                     | Action                                             |
| ------------ | --------------------------- | -------------------------------------------------- |
| `<leader>ac` | `:NvimAgents claude`        | Claude Code                                        |
| `<leader>ax` | `:NvimAgents codex`         | Codex                                              |
| `<leader>ao` | `:NvimAgents opencode`      | OpenCode                                           |
| `<leader>ag` | `:NvimAgents gemini`        | Gemini CLI                                         |
| `<leader>aa` | `:NvimAgents`               | Choose any registered agent                        |
| `<C-q>`      |                             | Hide the agent, from inside its terminal           |
| `<leader>al` | `:NvimAgentsChanges [name]` | List changes in the quickfix window                |
| `<leader>an` | `:NvimAgentsNext [name]`    | Go to the next change, across files                |
| `<leader>ap` | `:NvimAgentsPrev [name]`    | Go to the previous change                          |
| `<leader>ad` | `:NvimAgentsDiff [name]`    | Current file, before and after (`q` on the left closes) |
|              | `:NvimAgentsDiff! [name]`   | All changes as one patch, including deleted files  |
|              | `:NvimAgentsChanges! [name]`| Choose a session, including finished ones          |
|              | `:NvimAgentsReset [name]`   | Mark changes as reviewed; list only later ones     |

Without a name, commands use the current project's session that you used last.

## How tracking works

The folder is recorded just before the agent starts and compared with its current
state when you ask. So:

- Uncommitted work you already had is not reported.
- Changes the agent commits are still reported.
- Nested repositories and submodules are included.
- Your `.git` is only read. Snapshots live in Neovim's temporary directory and are
  deleted when Neovim exits, together with the change history.
- Files you save in this Neovim are left out. If you edit the same lines as the
  agent, they stay listed.

Limits:

- Changes are attributed by time, not by process. Anything else that writes to the
  folder while the agent runs (another agent, a shell command, a file explorer) is
  listed too. To separate agents, run them one after another or in different
  worktrees.
- Files ignored by Git, untracked files over 1 MB and files outside the project
  are not tracked.
- Your home directory and its parents are not tracked, unless they are in a
  repository. Agents still start there.

## Configuration

Defaults:

```lua
{
  terminal = { position = "right", size = 0.4 },
  keys = { -- false disables a key
    pick = "<leader>aa",
    changes = "<leader>al",
    next = "<leader>an",
    prev = "<leader>ap",
    diff = "<leader>ad",
    hide = "<C-q>",
  },
  track = {
    enable = true,
    max_file_size = 1024 * 1024, -- bytes, untracked files
    max_untracked = 20000,       -- files per repository
    timeout = 10000,             -- ms per Git command
  },
  auto_reload = true, -- reload unmodified buffers while an agent runs
}
```

## Tests

```sh
nvim --headless -u NONE -i NONE -l tests/headless.lua
```

## License

MIT
