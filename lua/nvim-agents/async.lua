--- Minimal coroutine helpers, so Git never blocks the editor.
local M = {}

--- Suspend the current coroutine until `start`'s callback is called.
function M.await(start)
  return coroutine.yield(start)
end

--- Run `fn` in a coroutine. Errors are reported instead of being lost.
function M.run(fn)
  local co = coroutine.create(fn)
  local function step(...)
    local ok, start = coroutine.resume(co, ...)
    if not ok then
      local trace = debug.traceback(co, tostring(start))
      vim.schedule(function()
        vim.notify("nvim-agents: " .. trace, vim.log.levels.ERROR)
      end)
    elseif coroutine.status(co) ~= "dead" then
      start(vim.schedule_wrap(step))
    end
  end
  step()
end

--- Run a command without blocking.
---@return vim.SystemCompleted
function M.system(cmd, opts)
  return M.await(function(resume)
    local ok, err = pcall(vim.system, cmd, opts, resume)
    if not ok then
      resume({ code = -1, stdout = "", stderr = tostring(err) })
    end
  end)
end

--- Run functions concurrently and wait for all of them. Rethrows the first error.
function M.all(fns)
  if #fns == 0 then
    return
  end
  local err
  M.await(function(resume)
    local left = #fns
    for _, fn in ipairs(fns) do
      M.run(function()
        local ok, e = pcall(fn)
        if not ok then
          err = err or e
        end
        left = left - 1
        if left == 0 then
          resume()
        end
      end)
    end
  end)
  if err then
    error(err, 0)
  end
end

--- Run `fn` while holding `owner`'s lock. Waiters run in arrival order.
function M.lock(owner, fn)
  owner.waiting = owner.waiting or {}
  if owner.locked then
    M.await(function(resume)
      table.insert(owner.waiting, resume)
    end)
  end
  owner.locked = true
  local ok, result = pcall(fn)
  local nxt = table.remove(owner.waiting, 1)
  if nxt then
    nxt() -- ownership moves straight to the next waiter
  else
    owner.locked = false
  end
  if not ok then
    error(result, 0)
  end
  return result
end

return M
