local nio = require("nio")
local log = require("neotest-tryke.logger")

local M = {}

--- The nvim-dap adapter type. Tryke has its own instead of using `python`, so
--- debugging needs neither nvim-dap-python nor a particular shape of
--- `dap.adapters.python`: the server has already started debugpy, and all that
--- is left is to connect to it.
local ADAPTER_TYPE = "tryke"

---@class neotest-tryke.DebugReady  Params of the server's `debug_ready`.
---@field run_id string
---@field adapter string
---@field host string
---@field port number
---@field pid number

--- Load nvim-dap, or raise an error that says what is missing.
---@async
function M.load()
  -- Requiring dap runs vimscript functions, which only the main loop allows.
  nio.scheduler()
  local ok, dap = pcall(require, "dap")
  if not ok then
    log.debug("debugger: cannot load nvim-dap:", tostring(dap))
    error("debugging tests needs nvim-dap (https://github.com/mfussenegger/nvim-dap)", 0)
  end
  return dap
end

--- Build the configuration passed to `dap.run`. `extra` is the user's
--- `strategies.dap` from the neotest setup; it cannot change what to attach to.
---@param ready neotest-tryke.DebugReady
---@param name string
---@param extra table|nil
function M._build_config(ready, name, extra)
  return vim.tbl_extend("force", extra or {}, {
    type = ADAPTER_TYPE,
    request = "attach",
    name = "tryke: " .. name,
    connect = { host = ready.host, port = ready.port },
  })
end

--- How long nvim-dap may take to attach. It only warns about an adapter that
--- does not answer, so the limit is ours. Longer than its connection retries.
M._attach_timeout_ms = 15000

--- Attach nvim-dap to a worker that waits for a debugger. Must run on the main
--- loop. `on_failure` is called if the debugger does not get as far as letting
--- the worker continue, since the worker would otherwise wait forever.
---
--- Returns a function that ends the session if it is still open.
---@param ready neotest-tryke.DebugReady
---@param opts { name: string, extra: table|nil, on_failure: fun() }
---@return fun() close
function M.attach(dap, ready, opts)
  local key = "neotest-tryke-" .. ready.run_id
  local config = M._build_config(ready, opts.name, opts.extra)
  local listeners = dap.listeners.after
  local timer = assert(vim.uv.new_timer())
  -- Whether the worker has been let go.
  local attached = false
  -- Whether attaching has succeeded, failed or been given up on.
  local settled = false

  local function is_ours(session)
    return vim.deep_equal(session.config.connect, config.connect)
  end

  local function open_session()
    for _, session in pairs(dap.sessions()) do
      if is_ours(session) then
        return session
      end
    end
  end

  local function settle()
    settled = true
    listeners.initialize[key] = nil
    listeners.configurationDone[key] = nil
    if not timer:is_closing() then
      timer:close()
    end
  end

  local function close()
    settle()
    local session = open_session()
    if not session then
      return
    end
    if attached then
      -- The worker belongs to the server, which decides when it exits.
      session:disconnect({ terminateDebuggee = false })
    else
      session:close()
    end
  end

  local function fail(reason)
    if settled then
      return
    end
    log.warn("debugger: could not attach:", reason)
    close()
    opts.on_failure()
  end

  dap.adapters[ADAPTER_TYPE] = dap.adapters[ADAPTER_TYPE]
    or function(callback, adapter_config)
      callback({
        type = "server",
        host = adapter_config.connect.host,
        port = adapter_config.connect.port,
        options = { source_filetype = "python" },
      })
    end

  -- nvim-dap reports this error but leaves the session open.
  listeners.initialize[key] = function(session, err)
    if err and is_ours(session) then
      fail(tostring(err))
    end
  end
  -- The last step of attaching: the worker waits until this request.
  listeners.configurationDone[key] = function(session, err)
    if not is_ours(session) then
      return
    end
    if err then
      fail(tostring(err))
    else
      attached = true
      settle()
    end
  end
  timer:start(
    M._attach_timeout_ms,
    0,
    vim.schedule_wrap(function()
      fail("timed out")
    end)
  )

  log.info("debugger: attaching to", ready.host, ready.port, "pid =", ready.pid)
  dap.run(config, {
    filetype = "python",
    -- Without this, a session of the same name that is still open would be
    -- restarted against its old port.
    new = true,
    -- nvim-dap can call this outside the main loop.
    after = vim.schedule_wrap(function()
      fail("the session ended")
    end),
  })
  return close
end

return M
