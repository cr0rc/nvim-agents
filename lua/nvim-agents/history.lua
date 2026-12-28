--- Probe the selected CLI's local session store before offering to resume.
local async = require("nvim-agents.async")
local M = {}

local function nonempty(path)
  local stat = vim.uv.fs_stat(path)
  return stat and stat.type == "file" and stat.size > 0
end

local function contains(dir, matches)
  local scan = vim.uv.fs_scandir(dir)
  if not scan then return false end
  while true do
    local name = vim.uv.fs_scandir_next(scan)
    if not name then return false end
    if matches(name, dir .. "/" .. name) then return true end
  end
end

local function query(db, sql)
  if not nonempty(db) or vim.fn.executable("sqlite3") == 0 then return false end
  local result = async.system({ "sqlite3", "-readonly", db, sql }, { timeout = 1500 })
  return result.code == 0 and vim.trim(result.stdout or "") == "1"
end

function M.exists(name, agent, cwd)
  if not cwd then return false end
  if agent.has_session then return agent.has_session(cwd) end
  local function env(key)
    return (agent.env or {})[key] or vim.env[key]
  end
  local home = env("HOME") or vim.uv.os_homedir()
  local function transcript(file, path)
    return file:match("%.jsonl$") and nonempty(path)
  end
  if name == "pi" then
    local key = cwd:gsub("^[/\\]", ""):gsub("[/\\:]", "-")
    return contains((env("PI_CODING_AGENT_DIR") or home .. "/.pi/agent") .. "/sessions/--" .. key .. "--", transcript)
  elseif name == "claude" then
    return contains((env("CLAUDE_CONFIG_DIR") or home .. "/.claude") .. "/projects/" .. cwd:gsub("[^%w]", "-"), transcript)
  elseif name == "aider" then
    local git = vim.fs.root(cwd, ".git") or cwd
    return nonempty(git .. "/.aider.chat.history.md")
  elseif name == "gemini" then
    return contains(home .. "/.gemini/tmp/" .. vim.fn.sha256(cwd) .. "/chats", function(file, path)
      return file:match("^session%-.*%.json$") and nonempty(path)
    end)
  elseif name == "copilot" then
    return contains((env("COPILOT_HOME") or home .. "/.copilot") .. "/session-state", function(_, path)
      if not nonempty(path .. "/events.jsonl") then return false end
      local meta = io.open(path .. "/workspace.yaml")
      if not meta then return false end
      local found = false
      for line in meta:lines() do
        if line == "cwd: " .. cwd or line == "cwd: " .. vim.json.encode(cwd) then
          found = true
          break
        end
      end
      meta:close()
      return found
    end)
  elseif name == "cursor" then
    local xdg = env("XDG_CONFIG_HOME")
    local chats = (env("CURSOR_CONFIG_DIR") or (xdg and xdg .. "/cursor") or home .. "/.cursor") .. "/chats"
    if not vim.uv.fs_stat(chats) or vim.fn.executable("openssl") == 0 then return false end
    local res = async.system({ "openssl", "dgst", "-md5" }, { stdin = cwd, timeout = 1500 })
    local key = res.code == 0 and (res.stdout or ""):match("(%x+)%s*$")
    return key and contains(chats .. "/" .. key, function(_, path) return nonempty(path .. "/store.db") end)
  end
  local path = "'" .. cwd:gsub("'", "''") .. "'"
  if name == "opencode" then
    return query((env("XDG_DATA_HOME") or home .. "/.local/share") .. "/opencode/opencode.db",
      "SELECT 1 FROM session WHERE directory=" .. path .. " AND parent_id IS NULL AND time_archived IS NULL LIMIT 1")
  elseif name == "codex" then
    local dbdir = env("CODEX_SQLITE_HOME") or env("CODEX_HOME") or home .. "/.codex"
    return query(dbdir .. "/state_5.sqlite",
      "SELECT 1 FROM threads WHERE cwd=" .. path .. " AND archived=0 AND source IN ('cli','vscode') LIMIT 1")
  end
  return false
end

return M
