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

--- Attach nvim-dap to a worker that waits for a debugger. Must run on the main
--- loop. `on_failure` is called if the session ends before the debugger is
--- ready, since the worker would otherwise wait forever.
---
--- Returns a function that ends the session if it is still open.
---@param ready neotest-tryke.DebugReady
---@param opts { name: string, extra: table|nil, on_failure: fun() }
---@return fun() close
function M.attach(dap, ready, opts)
  local key = "neotest-tryke-" .. ready.run_id
  local session = nil
  local closed = false
  local close_requested = false

  local function close()
    close_requested = true
    if session and not closed then
      -- The worker belongs to the server, which decides when it exits.
      session:disconnect({ terminateDebuggee = false })
    end
  end

  dap.adapters[ADAPTER_TYPE] = dap.adapters[ADAPTER_TYPE]
    or function(callback, config)
      callback({
        type = "server",
        host = config.connect.host,
        port = config.connect.port,
        options = { source_filetype = "python" },
      })
    end

  local config = M._build_config(ready, opts.name, opts.extra)
  dap.listeners.after.event_initialized[key] = function(initialized)
    local connect = initialized.config.connect
    if type(connect) ~= "table" or not vim.deep_equal(connect, config.connect) then
      return
    end
    dap.listeners.after.event_initialized[key] = nil
    session = initialized
    if close_requested then
      close()
    end
  end

  log.info("debugger: attaching to", ready.host, ready.port, "pid =", ready.pid)
  dap.run(config, {
    filetype = "python",
    -- Without this, a session of the same name that is still open would be
    -- restarted against its old port.
    new = true,
    after = function()
      closed = true
      dap.listeners.after.event_initialized[key] = nil
      if not session and not close_requested then
        opts.on_failure()
      end
    end,
  })
  return close
end

return M
