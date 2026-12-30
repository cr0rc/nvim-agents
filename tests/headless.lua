-- nvim --headless -u NONE -i NONE -l tests/headless.lua
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.o.columns, vim.o.lines = 150, 40
vim.o.swapfile = false
vim.g.mapleader = " "

local messages = {}
vim.notify = function(msg)
  messages[#messages + 1] = msg
end
local function wait(what, fn)
  if not vim.wait(8000, fn, 20) then
    error("timed out: " .. what .. "\n" .. table.concat(messages, "\n"), 2)
  end
end
local function eq(expected, actual)
  if not vim.deep_equal(expected, actual) then
    error("expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual), 2)
  end
end
local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines, path)
end
local function git(root, ...)
  local id = { "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false" }
  local res =
    vim.system(vim.list_extend(vim.list_extend({ "git", "-C", root }, id), { ... })):wait()
  assert(res.code == 0, res.stderr)
  return res.stdout
end
local function test(name, fn)
  messages = {}
  fn()
  print("ok - " .. name .. "\n")
end

vim.fn.mkdir(vim.fn.tempname(), "p")
local tmp = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h"))
local numbers = vim.tbl_map(tostring, vim.fn.range(1, 30))

--- A repository with committed, staged and untracked content, and two nested
--- repositories: one with a commit and one without.
local function project(name)
  local root = tmp .. "/" .. name
  write(root .. "/a.txt", numbers)
  write(root .. "/gone.txt", { "bye" })
  write(root .. "/.gitignore", { "ignored.txt" })
  git(root, "init", "-q")
  git(root, "add", ".")
  git(root, "commit", "-qm", "one")
  write(root .. "/dirty.txt", { "user's uncommitted work" })
  write(root .. "/nested one/n.txt", { "n" })
  git(root .. "/nested one", "init", "-q")
  git(root .. "/nested one", "add", ".")
  git(root .. "/nested one", "commit", "-qm", "one")
  write(root .. "/empty/e.txt", { "e" })
  git(root .. "/empty", "init", "-q")
  return root
end

local agents = require("nvim-agents")
local terminal = require("nvim-agents.terminal")
-- a stand-in for an agent: runs each line it is given
local fake =
  { cmd = { "sh", "-c", 'while read -r l; do [ "$l" = quit ] && exit 0; eval "$l"; done' } }
agents.setup({
  agents = { fake = vim.tbl_extend("force", fake, { key = "<leader>af" }), claude = false },
})
agents.register("other", fake)

local function press(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mx", false)
end
local function launch(name)
  agents.toggle(name)
  wait(name .. " starts", function()
    local s = terminal.sessions[#terminal.sessions]
    return s and s.name == name and s.state == "running"
  end)
  vim.cmd.stopinsert()
  return terminal.sessions[#terminal.sessions]
end
local marker = 0
local function run(session, script)
  marker = marker + 1
  local done = tmp .. "/done" .. marker
  vim.fn.chansend(session.job, script .. "; touch '" .. done .. "'\n")
  wait(script, function()
    return vim.uv.fs_stat(done)
  end)
end
local function quit(session)
  vim.fn.chansend(session.job, "quit\n")
  wait("exit", function()
    return session.state == "ended"
      and (not vim.tbl_contains(terminal.sessions, session) or session.tracker.final)
  end)
end
--- The change list as { "path:line", ... }
local function list(name)
  vim.fn.setqflist({}, "r", { title = "", items = {} })
  messages = {}
  agents.changes(name)
  wait("list", function()
    return #vim.fn.getqflist() > 0 or #messages > 0
  end)
  vim.cmd.cclose()
  return vim.tbl_map(function(i)
    if i.valid == 0 then
      return i.text
    end
    local root = terminal.active.tracker.root
    return vim.api.nvim_buf_get_name(i.bufnr):sub(#root + 2) .. ":" .. i.lnum
  end, vim.fn.getqflist())
end
local function jump(fn, path, lnum)
  fn()
  wait("jump to " .. path .. ":" .. lnum, function()
    return vim.api.nvim_buf_get_name(0) == path and vim.api.nvim_win_get_cursor(0)[1] == lnum
  end)
end

test("registration and shortcuts", function()
  eq("Agent: fake", vim.fn.maparg("<leader>af", "n", false, true).desc)
  eq("", vim.fn.maparg("<leader>ac", "n"))
  agents.register("fake2", { cmd = "true", key = "<leader>az" })
  agents.unregister("fake2")
  eq("", vim.fn.maparg("<leader>az", "n"))
  eq({ "fake" }, vim.fn.getcompletion("NvimAgents fa", "cmdline"))
  assert(not pcall(agents.register, "bad", {}))
  agents.register("missing", "no-such-agent --flag")
  agents.toggle("missing")
  eq("nvim-agents: missing: command not found: no-such-agent", messages[1])
end)

local root = project("app")
test("agent picker offers normal launch and resume for the current directory", function()
  local select, toggle = vim.ui.select, agents.toggle
  local choice, index, picked = "pi", 2, nil
  local pi = require("nvim-agents.config").options.agents.pi
  local agent_dir = tmp .. "/pi-history"
  pi.env = { PI_CODING_AGENT_DIR = agent_dir }
  local picker_cwd = vim.uv.fs_realpath(vim.fn.getcwd())
  local session_file = agent_dir .. "/sessions/--" .. picker_cwd:sub(2):gsub("/", "-") .. "--/test.jsonl"
  local prompts = 0
  vim.ui.select = function(items, opts, accept)
    if opts.prompt ~= "Agent" then
      prompts = prompts + 1
      eq("pi", choice)
      eq({ "Start agent", "Resume last session" }, items)
      return accept(items[index], index)
    end
    local labels = {}
    local seen = {}
    for _, item in ipairs(items) do
      assert(not seen[item.name])
      seen[item.name] = true
      labels[opts.format_item(item)] = item
    end
    assert(labels.fake and not labels["fake (resume last session)"])
    if choice == "pi (running)" then assert(not labels["pi (resume last session)"]) end
    accept(assert(labels[choice]))
  end
  agents.toggle = function(name, args) picked = { name, args } end
  local session = { name = "pi", cwd = root, state = "running" }
  table.insert(terminal.sessions, session)
  agents.pick()
  eq({ "pi" }, picked)
  eq(0, prompts)
  write(session_file, { vim.json.encode({ type = "session", cwd = picker_cwd }) })
  vim.cmd.NvimAgents()
  eq({ "pi", { "--continue" } }, picked)
  picked = nil
  local codex = require("nvim-agents.config").options.agents.codex
  codex.has_session = function() return false end
  press("<leader>ar")
  eq({ "pi", { "--continue" } }, picked)
  codex.has_session = nil
  index = 1
  agents.pick()
  eq({ "pi" }, picked)
  picked, index = nil, nil
  agents.pick()
  eq(nil, picked)
  session.cwd = vim.uv.fs_realpath(vim.fn.getcwd())
  choice = "pi (running)"
  agents.pick()
  eq({ "pi" }, picked)
  table.remove(terminal.sessions)
  pi.env = nil
  vim.ui.select, agents.toggle = select, toggle
end)

test("launch, hide, show and focus with the shortcut", function()
  vim.cmd.cd(root)
  vim.cmd.edit("a.txt")
  local file_win = vim.api.nvim_get_current_win()
  press("<leader>af")
  wait("start", function()
    return terminal.sessions[1] and terminal.sessions[1].state == "running"
  end)
  local s = terminal.sessions[1]
  vim.cmd.stopinsert()
  eq(s.buf, vim.api.nvim_get_current_buf())
  press("<leader>af")
  eq({ file_win }, vim.api.nvim_tabpage_list_wins(0))
  press("<leader>af")
  eq(s.buf, vim.api.nvim_get_current_buf())
  vim.api.nvim_set_current_win(file_win)
  press("<leader>af")
  eq(s.buf, vim.api.nvim_get_current_buf())
  eq(1, #terminal.sessions)
  vim.cmd.only() -- hiding must also work for the last window
  press("<leader>af")
  assert(vim.api.nvim_get_current_buf() ~= s.buf)
  eq("running", s.state)
end)

local session = terminal.sessions[1]
test("lists edits, new and deleted files, commits and nested repositories", function()
  local before = { git(root, "status", "--porcelain"), git(root, "count-objects") }
  eq({}, list())
  eq({ "nvim-agents: no changes by fake" }, messages)
  eq(before, { git(root, "status", "--porcelain"), git(root, "count-objects") })

  run(session, "sed -i.bak -e 's/^5$/five/' -e '/^20$/d' a.txt; rm a.txt.bak gone.txt")
  run(session, "echo x > 'new file.txt'; echo x > ignored.txt; echo y >> dirty.txt")
  run(session, "echo y >> 'nested one/n.txt'; echo y >> empty/e.txt")
  run(session, "mkdir made; git -C made init -q; echo z > made/z.txt")
  local expected = {
    "a.txt:5",
    "a.txt:19",
    "dirty.txt:2",
    "empty/e.txt:2",
    "deleted: gone.txt",
    "made/z.txt:1",
    "nested one/n.txt:2",
    "new file.txt:1",
  }
  eq(expected, list())
  git(root, "add", "a.txt")
  git(root, "commit", "-qm", "by agent")
  eq(expected, list())
end)

test("next and previous go through changes and wrap around", function()
  vim.cmd.edit(root .. "/a.txt")
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  jump(agents.next, root .. "/a.txt", 5)
  jump(agents.next, root .. "/a.txt", 19)
  jump(agents.next, root .. "/dirty.txt", 2)
  jump(agents.prev, root .. "/a.txt", 19)
  jump(agents.prev, root .. "/a.txt", 5)
  jump(agents.prev, root .. "/new file.txt", 1)
  jump(agents.next, root .. "/a.txt", 5)
  press("<leader>af") -- from the terminal: the file opens beside it
  vim.cmd.stopinsert()
  jump(agents.next, root .. "/a.txt", 19)
  eq(2, #vim.api.nvim_tabpage_list_wins(0))
end)

test("diffs", function()
  agents.diff()
  wait("diff", function()
    return #vim.api.nvim_list_tabpages() == 2
  end)
  local wins = vim.api.nvim_tabpage_list_wins(0)
  eq(2, #wins)
  eq(numbers, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(wins[1]), 0, -1, false))
  assert(vim.wo[wins[1]].diff and vim.wo[wins[2]].diff)
  vim.cmd.tabclose()
  vim.cmd("NvimAgentsDiff!")
  wait("patch", function()
    return vim.bo.filetype == "diff"
  end)
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  assert(text:find("+five", 1, true) and text:find("-bye", 1, true))
  press("q")
  eq(1, #vim.api.nvim_list_tabpages())
end)

test("the user's own saves are left out", function()
  vim.cmd.edit(root .. "/a.txt")
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "mine", "mine" })
  vim.api.nvim_buf_set_lines(0, -1, -1, false, { "mine" })
  vim.cmd.write()
  vim.cmd.edit(root .. "/mine.txt")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "mine" })
  vim.cmd.write()
  vim.cmd.edit({ root .. "/ignored.txt", bang = true })
  vim.cmd.write()
  local result = list()
  eq({ "a.txt:7", "a.txt:21", "dirty.txt:2" }, vim.list_slice(result, 1, 3))
  eq(8, #result)
  -- undoing the agent's edit removes it from the list
  vim.cmd.edit(root .. "/a.txt")
  vim.api.nvim_buf_set_lines(0, 6, 7, false, { "5" })
  vim.cmd.write()
  eq({ "a.txt:21", "dirty.txt:2" }, vim.list_slice(list(), 1, 2))
end)

test("open buffers follow the agent", function()
  vim.cmd.edit(root .. "/dirty.txt")
  local buf = vim.api.nvim_get_current_buf()
  run(session, "echo live >> dirty.txt")
  wait("reload", function()
    return vim.api.nvim_buf_get_lines(buf, -2, -1, false)[1] == "live"
  end)
end)

test("reset, then a deleted nested repository", function()
  agents.reset()
  wait("reset", function()
    return #messages > 0
  end)
  eq({}, list())
  run(session, "rm -rf 'nested one'")
  eq({ "deleted: nested one/n.txt" }, list())
end)

test("finished sessions keep only their own changes", function()
  quit(session)
  assert(not vim.api.nvim_buf_is_valid(session.buf))
  write(root .. "/later.txt", { "someone else" })
  eq({ "deleted: nested one/n.txt" }, list("fake"))
  local other = launch("other")
  run(other, "echo o > other.txt")
  eq({ "other.txt:1" }, list("other"))
  eq({ "deleted: nested one/n.txt" }, list("fake"))
  quit(other)
end)

test("finished diffs preserve the agent's output after a later save", function()
  vim.cmd.edit(root .. "/other.txt")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "later save" })
  vim.cmd.write()
  vim.cmd("NvimAgentsDiff! other")
  wait("finished patch", function() return vim.bo.filetype == "diff" end)
  assert(vim.tbl_contains(vim.api.nvim_buf_get_lines(0, 0, -1, false), "+o"))
  vim.cmd.tabclose()
  vim.cmd("NvimAgentsDiff other")
  wait("finished file diff", function() return vim.wo.diff end)
  eq({ "o" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  assert(not vim.bo.modifiable)
  vim.cmd.tabclose()
  eq({ "later save" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
end)

test("reset from an unrelated project leaves finished changes available", function()
  local unrelated = tmp .. "/unrelated"
  vim.fn.mkdir(unrelated, "p")
  vim.cmd.cd(unrelated)
  vim.cmd.NvimAgentsReset()
  eq({ "nvim-agents: no tracked agent session" }, messages)
  vim.cmd.cd(root)
  eq({ "other.txt:1" }, list("other"))
end)

test("launches a relative executable in its configured working directory", function()
  local dir = tmp .. "/runner-project"
  write(dir .. "/runner", { "#!/bin/sh", "echo yes > launched" })
  assert(vim.fn.setfperm(dir .. "/runner", "rwx------") == 1)
  for _, cmd in ipairs({ { "./runner" }, "./runner" }) do
    agents.register("localrunner", { cwd = dir, cmd = cmd })
    agents.toggle("localrunner")
    wait("relative command exits", function()
      local s = terminal.active
      return s and s.name == "localrunner" and s.tracker and s.tracker.final
    end)
    eq({ "yes" }, vim.fn.readfile(dir .. "/launched"))
    vim.fn.delete(dir .. "/launched")
  end
end)

test("passes default and one-off launch arguments literally", function()
  local dir = tmp .. "/arguments"
  write(dir .. "/runner", { "#!/bin/sh", 'printf "%s\\n" "$@" > received', 'read -r line' })
  assert(vim.fn.setfperm(dir .. "/runner", "rwx------") == 1)
  for _, cmd in ipairs({ "./runner", { "./runner" } }) do
    agents.register("arguments", { cwd = dir, cmd = cmd, args = { "--default" } })
    vim.cmd([[NvimAgents arguments resume --last two\ words $HOME]])
    wait("arguments recorded", function() return vim.uv.fs_stat(dir .. "/received") end)
    eq({ "--default", "resume", "--last", "two words", "$HOME" }, vim.fn.readfile(dir .. "/received"))
    local s = terminal.active
    vim.cmd("NvimAgents arguments --continue")
    assert(messages[#messages]:find("already has a terminal", 1, true))
    quit(s)
    vim.fn.delete(dir .. "/received")
  end
end)

test("folders without Git, worktrees and subdirectories", function()
  local plain = tmp .. "/plain"
  write(plain .. "/p.txt", { "p" })
  vim.cmd.cd(plain)
  local s = launch("other")
  run(s, "echo q >> p.txt")
  eq({ "p.txt:2" }, list())
  assert(not vim.uv.fs_stat(plain .. "/.git"))
  quit(s)

  git(root, "worktree", "add", "-q", tmp .. "/tree")
  write(tmp .. "/tree/sub/s.txt", { "s" })
  vim.cmd.cd(tmp .. "/tree/sub")
  s = launch("other")
  run(s, "echo q >> ../a.txt")
  eq({ "a.txt:30" }, list())
  quit(s)
end)

test("an agent without changes leaves nothing behind", function()
  local count = #terminal.sessions
  local s = launch("other")
  local dir = s.tracker.dir
  quit(s)
  eq(count, #terminal.sessions)
  assert(not vim.uv.fs_stat(dir))
end)

test("the home directory is not tracked, but the agent still starts", function()
  vim.cmd.cd(vim.fs.dirname(vim.uv.os_homedir()))
  local s = launch("other")
  assert(messages[1]:find("refusing to snapshot", 1, true))
  eq(nil, s.tracker)
  quit(s)
end)

test("window positions", function()
  vim.cmd.cd(root)
  for _, position in ipairs({ "left", "right", "top", "bottom", "float" }) do
    agents.register("pos", vim.tbl_extend("force", fake, { position = position }))
    local s = launch("pos")
    local config = vim.api.nvim_win_get_config(0)
    eq(position == "float" and "editor" or "", config.relative)
    local win = vim.api.nvim_get_current_win()
    local measure = (position == "top" or position == "bottom") and vim.api.nvim_win_get_height
      or vim.api.nvim_win_get_width
    local initial = measure(win)
    press("<F7>")
    assert(measure(win) < initial)
    press("<F8>")
    eq(initial, measure(win))
    press("<F9>")
    eq(s.buf, vim.api.nvim_get_current_buf())
    eq(vim.o.columns, vim.api.nvim_win_get_width(0))
    eq(vim.o.lines - vim.o.cmdheight, vim.api.nvim_win_get_height(0))
    press("<F9>")
    eq(win, vim.api.nvim_get_current_win())
    eq(s.buf, vim.api.nvim_get_current_buf())
    eq(initial, measure(win))
    press("<F9>")
    press("<C-q>")
    eq({}, vim.fn.win_findbuf(s.buf))
    vim.cmd.cd(tmp)
    press("<leader>a.")
    eq(s.job, vim.b.terminal_job_id)
    vim.cmd.NvimAgentsReopen()
    vim.cmd.cd(root)
    eq(s.buf, vim.api.nvim_get_current_buf())
    quit(s)
  end
end)
test("reopen a floating agent moved to a right split", function()
  agents.register("moved", vim.tbl_extend("force", fake, { position = "float" }))
  local s = launch("moved")
  vim.cmd("wincmd L")
  vim.api.nvim_win_set_width(0, 36)
  press("<C-q>")
  eq({}, vim.fn.win_findbuf(s.buf))
  press("<leader>a.")
  local win = vim.api.nvim_get_current_win()
  local layout = vim.fn.winlayout()
  eq("row", layout[1])
  eq({ "leaf", win }, layout[2][#layout[2]])
  eq(36, vim.api.nvim_win_get_width(win))
  eq(s.job, vim.b.terminal_job_id)
  quit(s)
end)

test("Codex detects the embedded terminal when the host advertises graphics", function()
  vim.cmd.cd(root)
  local host = vim.env.KITTY_WINDOW_ID
  vim.env.KITTY_WINDOW_ID = "42"
  agents.register("codex", fake)
  local s = launch("codex")
  local output = tmp .. "/codex-terminal-env"
  run(s, [[printf '%s\n' "$TERM_PROGRAM" "${KITTY_WINDOW_ID-unset}" > ]] .. vim.fn.shellescape(output))
  eq({ "nvim", "unset" }, vim.fn.readfile(output))
  eq("42", vim.env.KITTY_WINDOW_ID)
  vim.env.KITTY_WINDOW_ID = host
  quit(s)
end)
print("all passed\n")
