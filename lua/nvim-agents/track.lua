--- Change tracking.
---
--- A tracker records the state of a folder when an agent starts and compares it
--- with the folder later. Snapshots are Git trees kept in a temporary "shadow"
--- repository, so the user's own .git (index, objects, stashes) is only read.
--- Comparing trees rather than running `git diff` means that changes the agent
--- commits are still found, and folders without Git work too.
---
--- Git does not look inside nested repositories, so each gets its own store.
---
--- All functions except new() and dispose() must run inside async.run().
local async = require("nvim-agents.async")
local config = require("nvim-agents.config")

local M = {}
local uv = vim.uv

---@diagnostic disable-next-line: deprecated
local text_diff = vim.text and vim.text.diff or vim.diff

---@class nvim_agents.Store one shadow repository
---@field root string
---@field dir string
---@field empty string id of the empty tree

---@class nvim_agents.Tracker
---@field root string
---@field dir string
---@field stores table<string, nvim_agents.Store>
---@field skipped table<string, string> nested repositories that failed, with the reason
---@field base table<string, string> root -> tree when the agent started
---@field final? table<string, string> root -> tree when the agent exited

---@class nvim_agents.Hunk
---@field lnum integer
---@field added integer
---@field removed integer
---@field text string

---@class nvim_agents.Change
---@field path string absolute path
---@field rel string path relative to the tracker root
---@field status "A"|"M"|"D"|"T"
---@field old string
---@field new string
---@field binary boolean
---@field hunks nvim_agents.Hunk[]

------------------------------------------------------------ Git
local function system(cmd, opts)
  opts = vim.tbl_extend("force", { timeout = config.options.track.timeout }, opts or {})
  return async.system(cmd, opts)
end

local function check(res, what, allowed)
  if res.code ~= 0 and res.code ~= allowed then
    local reason = res.code == 124 and "timed out" or vim.trim(res.stderr or "")
    error(("git %s: %s"):format(what, reason), 0)
  end
  return res.stdout or ""
end

--- Run Git on a shadow repository, whatever the exit code.
---@return vim.SystemCompleted
local function try_git(store, args, opts)
  -- stylua: ignore
  local cmd = {
    "git", "--git-dir=" .. store.dir, "--work-tree=" .. store.root,
    "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
  }
  vim.list_extend(cmd, args)
  return system(cmd, {
    cwd = store.root,
    stdin = opts and opts.stdin,
    env = { GIT_INDEX_FILE = opts and opts.index or (store.dir .. "/index") },
  })
end

---@return string stdout
local function git(store, args, opts)
  return check(try_git(store, args, opts), args[1], opts and opts.allowed)
end

local function split0(s)
  return vim.split(s, "\0", { plain = true, trimempty = true })
end

local function is_dir(path)
  local stat = uv.fs_stat(path)
  return stat ~= nil and stat.type == "directory"
end

--- Prepare a shadow repository for `root`, borrowing the index and objects of
--- the real one (when there is one) so tracked files need no rehashing.
---@return nvim_agents.Store
local function new_store(root, dir)
  local store = { root = root, dir = dir }
  local rev = { "git", "rev-parse", "--path-format=absolute" }
  local info = system(
    vim.list_extend(rev, {
      "--show-object-format",
      "--git-path",
      "index",
      "--git-path",
      "objects",
      "--git-path",
      "info/exclude",
    }),
    { cwd = root }
  )
  local format, index, objects, exclude
  if info.code == 0 then
    format, index, objects, exclude = unpack(vim.split(info.stdout, "\n"))
  end

  local init = { "git", "--git-dir=" .. dir, "init", "-q", "--template=" }
  if format then
    init[#init + 1] = "--object-format=" .. format
  end
  check(system(init, { cwd = root }), "init")

  if format then
    vim.fn.mkdir(dir .. "/objects/info", "p")
    vim.fn.writefile({ objects }, dir .. "/objects/info/alternates")
    if uv.fs_stat(exclude) then
      vim.fn.mkdir(dir .. "/info", "p")
      uv.fs_copyfile(exclude, dir .. "/info/exclude")
    end
    local stat = uv.fs_stat(index)
    if stat and uv.fs_copyfile(index, dir .. "/index") then
      -- Git compares file times with the index's own time to spot files edited
      -- right after it was written, so the copy must not look newer.
      uv.fs_utime(dir .. "/index", stat.mtime.sec, stat.mtime.sec)
      -- e.g. a split index, which cannot be copied on its own
      if try_git(store, { "ls-files", "-s" }).code ~= 0 then
        uv.fs_unlink(dir .. "/index")
      end
    end
  end
  store.empty = vim.trim(git(store, { "mktree" }, { stdin = "" }))
  return store
end

--- Record the folder as it is now.
---@return string tree, string[] nested roots of repositories directly inside this one
local function capture(store)
  -- exit code 1: some files were unreadable and have been left out
  git(store, { "add", "-u", "--ignore-errors" }, { allowed = 1 })

  local opts = config.options.track
  local add, nested = {}, {}
  for _, rel in ipairs(split0(git(store, { "ls-files", "-o", "--exclude-standard", "-z" }))) do
    local path = store.root .. "/" .. rel
    if rel:sub(-1) == "/" then
      nested[#nested + 1] = path:sub(1, -2)
    else
      local stat = uv.fs_lstat(path)
      if
        stat
        and stat.size <= opts.max_file_size
        and (stat.type == "link" or (stat.type == "file" and uv.fs_access(path, "R")))
      then
        add[#add + 1] = rel
      end
    end
  end
  if #add > opts.max_untracked then
    error(("%s has %d untracked files (track.max_untracked)"):format(store.root, #add), 0)
  end
  if #add > 0 then
    git(store, { "update-index", "--add", "--remove", "-z", "--stdin" }, {
      stdin = table.concat(add, "\0") .. "\0",
    })
  end

  for _, entry in ipairs(split0(git(store, { "ls-files", "-s", "-z" }))) do
    local rel = entry:match("^160000 [^\t]*\t(.*)$")
    if rel and uv.fs_stat(store.root .. "/" .. rel .. "/.git") then
      nested[#nested + 1] = store.root .. "/" .. rel
    end
  end
  return vim.trim(git(store, { "write-tree" })), nested
end

------------------------------------------------------------ snapshots
---@param tr nvim_agents.Tracker
---@return table<string, string> trees root -> tree
local function snapshot(tr)
  local trees, seen = {}, {}

  local function visit(root)
    if seen[root] or tr.skipped[root] then
      return
    end
    seen[root] = true
    if not is_dir(root) then
      return -- deleted: compares as empty
    end
    local ok, err = pcall(function()
      if not tr.stores[root] then
        tr.count = (tr.count or 0) + 1
        tr.stores[root] = new_store(root, tr.dir .. "/" .. tr.count)
      end
      local tree, nested = capture(tr.stores[root])
      trees[root] = tree
      async.all(vim.tbl_map(function(path)
        return function()
          visit(path)
        end
      end, nested))
    end)
    if not ok then
      if root == tr.root then
        error(err, 0)
      end
      tr.skipped[root] = err
      vim.notify(("nvim-agents: not tracking %s: %s"):format(root, err), vim.log.levels.WARN)
    end
  end

  visit(tr.root)
  for _, root in ipairs(vim.tbl_keys(tr.stores)) do
    visit(root)
  end
  return trees
end

---@return nvim_agents.Tracker
function M.new()
  return { dir = vim.fn.tempname(), stores = {}, skipped = {}, base = {} }
end

--- Take the first snapshot, before the agent runs. Covers the repository
--- containing `cwd`, or `cwd` itself outside Git.
---@param tr nvim_agents.Tracker
function M.start(tr, cwd)
  if vim.fn.executable("git") == 0 then
    error("git is not installed", 0)
  end
  cwd = assert(uv.fs_realpath(cwd))
  local top = system({ "git", "rev-parse", "--show-toplevel" }, { cwd = cwd })
  local root = top.code == 0 and uv.fs_realpath((top.stdout:gsub("\n$", ""))) or cwd
  local home = uv.fs_realpath(uv.os_homedir()) or ""
  if top.code ~= 0 and (root == "/" or vim.startswith(home .. "/", root .. "/")) then
    error("refusing to snapshot " .. root .. "; open Neovim in a project folder", 0)
  end
  tr.root = root
  vim.fn.mkdir(tr.dir, "p", tonumber("700", 8))
  tr.base = async.lock(tr, function()
    return snapshot(tr)
  end)
end

--- Freeze the result: later changes no longer count.
function M.finish(tr)
  async.lock(tr, function()
    tr.final = snapshot(tr)
  end)
end

--- Accept everything so far; only later changes will be reported.
function M.reset(tr)
  async.lock(tr, function()
    tr.base = vim.deepcopy(tr.final or snapshot(tr))
  end)
end

function M.dispose(tr)
  vim.fn.delete(tr.dir, "rf")
end

------------------------------------------------------------ comparing
local function read_blobs(store, ids)
  local blobs = {}
  if #ids == 0 then
    return blobs
  end
  local out = git(store, { "cat-file", "--batch" }, { stdin = table.concat(ids, "\n") .. "\n" })
  local pos = 1
  while pos <= #out do
    local eol = assert(out:find("\n", pos, true))
    local id, size = out:sub(pos, eol - 1):match("^(%x+) blob (%d+)$")
    if not id then
      error("git cat-file: " .. out:sub(pos, eol - 1), 0)
    end
    blobs[id] = out:sub(eol + 1, eol + tonumber(size))
    pos = eol + tonumber(size) + 2
  end
  return blobs
end

---@param c nvim_agents.Change
local function add_hunks(c)
  if c.binary or c.status == "D" then
    c.hunks = { { lnum = 1, added = 0, removed = 0, text = c.binary and "binary file" or "" } }
    return
  end
  local lines = vim.split(c.new, "\n", { plain = true })
  local indices = text_diff(c.old, c.new, { result_type = "indices" })
  for _, h in
    ipairs(indices --[[@as integer[][] ]])
  do
    local lnum = math.max(h[3], 1)
    c.hunks[#c.hunks + 1] = {
      lnum = lnum,
      removed = h[2],
      added = h[4],
      text = h[4] > 0 and vim.trim(lines[lnum] or "") or "(lines removed)",
    }
  end
  if #c.hunks == 0 then
    local text = c.status == "A" and "empty file" or "mode changed"
    c.hunks[1] = { lnum = 1, added = 0, removed = 0, text = text }
  end
end

--- Everything that changed since the agent started, sorted by path.
---@param tr nvim_agents.Tracker
---@return nvim_agents.Change[]
function M.changes(tr)
  return async.lock(tr, function()
    local now = tr.final or snapshot(tr)
    local out = {}
    for root, store in pairs(tr.stores) do
      local old, new = tr.base[root] or store.empty, now[root] or store.empty
      if not tr.skipped[root] and old ~= new then
        -- a deleted repository has no folder left to run Git in
        local at = is_dir(root) and store or { root = tr.dir, dir = store.dir }
        local raw = split0(git(at, { "diff-tree", "-r", "--raw", "-z", "--no-renames", old, new }))
        local ids, entries = {}, {}
        for i = 1, #raw, 2 do
          local m1, m2, id1, id2, status = raw[i]:match("^:(%d+) (%d+) (%x+) (%x+) (%a)")
          if m1 ~= "160000" and m2 ~= "160000" then
            entries[#entries + 1] = { id1, id2, status, raw[i + 1] }
            for _, id in ipairs({ id1, id2 }) do
              if not id:match("^0+$") then
                ids[#ids + 1] = id
              end
            end
          end
        end
        local blobs = read_blobs(at, ids)
        for _, e in ipairs(entries) do
          local path = root .. "/" .. e[4]
          local change = {
            path = path,
            rel = path:sub(#tr.root + 2),
            status = e[3],
            old = blobs[e[1]] or "",
            new = blobs[e[2]] or "",
            hunks = {},
          }
          change.binary = (change.old .. change.new):find("\0", 1, true) ~= nil
          add_hunks(change)
          out[#out + 1] = change
        end
      end
    end
    table.sort(out, function(a, b)
      return a.path < b.path
    end)
    return out
  end)
end

------------------------------------------------------------ the user's own edits
--- Apply the edit before -> after to `current`; nil when they overlap.
local function merge(store, current, before, after)
  if current == before then
    return after
  end
  if (current .. before .. after):find("\0", 1, true) then
    return nil
  end
  local files = {}
  for i, text in ipairs({ current, before, after }) do
    files[i] = store.dir .. "/merge-" .. i
    local f = assert(io.open(files[i], "wb"))
    f:write(text)
    f:close()
  end
  local res = try_git(store, { "merge-file", "-p", unpack(files) })
  return res.code == 0 and res.stdout or nil
end

local function amend(store, tree, rel, before, after)
  local entry = split0(git(store, { "ls-tree", "-z", tree, "--", rel }))[1]
  local mode, id
  if entry then
    mode, id = entry:match("^(%d+) blob (%x+)\t")
    if not before or not mode or mode == "120000" then
      return tree
    end
  elseif before then
    return tree -- the agent created this file
  else
    mode = uv.fs_access(store.root .. "/" .. rel, "X") and "100755" or "100644"
  end
  local content = id and merge(store, read_blobs(store, { id })[id], before, after)
    or not id and after
  if not content then
    return tree
  end
  local blob = git(store, { "hash-object", "-w", "--stdin", "--path=" .. rel }, { stdin = content })
  local index = store.dir .. "/index-amend"
  git(store, { "read-tree", tree }, { index = index })
  local info = ("%s,%s,%s"):format(mode, vim.trim(blob), rel)
  git(store, { "update-index", "--add", "--cacheinfo", info }, { index = index })
  return vim.trim(git(store, { "write-tree" }, { index = index }))
end

--- Leave out an edit the user saved from Neovim, by applying the same edit to
--- the running session's baseline. If it touches the agent's own lines, the result is a
--- mix of both and stays listed.
---@param tr nvim_agents.Tracker
---@param path string real path
---@param before string|nil content on disk before saving; nil for a new file
---@param after string
function M.absorb(tr, path, before, after)
  async.lock(tr, function()
    local store
    for root, s in pairs(tr.stores) do
      if vim.startswith(path, root .. "/") and (not store or #root > #store.root) then
        store = s
      end
    end
    if not store or tr.skipped[store.root] or before == after then
      return
    end
    local rel = path:sub(#store.root + 2)
    if not before then
      local ignored = try_git(store, { "check-ignore", "-q", "--", rel }).code == 0
      if ignored or #after > config.options.track.max_file_size then
        return
      end
    end
    if not tr.final and tr.base[store.root] then
      tr.base[store.root] = amend(store, tr.base[store.root], rel, before, after)
    end
  end)
end

function M.covers(tr, path)
  return tr.root ~= nil and vim.startswith(path .. "/", tr.root .. "/")
end

return M
