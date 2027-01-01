-- The specs change directory, so the relative path from test/bin/lua is not enough.
local plugin = vim.uv.cwd()
package.path = plugin .. "/lua/?.lua;" .. plugin .. "/lua/?/init.lua;" .. package.path

local nio = require("nio")

local TRYKE = os.getenv("TRYKE_COMMAND") or "tryke"
local PYTHON = os.getenv("TRYKE_PYTHON") or "python3"

local SAMPLE = [[
from tryke import expect, test


@test
def passes():
    expect(1).to_equal(1)


@test
def fails():
    expect(1).to_equal(2)
]]

-- Publishes "<worker pid> <server pid>", then blocks while `hold` exists.
local SLOW = [[
import os
import time
from pathlib import Path

from tryke import test

ROOT = Path(__file__).parent


@test
def slow():
    tmp = ROOT / "pids.tmp"
    tmp.write_text(f"{os.getpid()} {os.getppid()}")
    tmp.replace(ROOT / "pids")
    deadline = time.monotonic() + 30
    while (ROOT / "hold").exists() and time.monotonic() < deadline:
        time.sleep(0.01)
]]

local function write(path, content)
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local function wait_for(what, pred)
  assert(vim.wait(20000, pred, 20), "timed out waiting for " .. what)
end

--- A project configured only by tryke.toml, opened in a fresh neotest.
--- `opts.dir` puts the tests in a subdirectory and opens Neovim there.
--- `opts.sample` replaces the content of test_sample.py.
local function open_project(mode, opts)
  opts = opts or {}
  local root = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h"))
    .. "/"
    .. mode
    .. vim.uv.hrtime()
  vim.fn.mkdir(root, "p")
  write(root .. "/tryke.toml", "")
  if opts.dir then
    root = root .. "/" .. opts.dir
    vim.fn.mkdir(root)
  end
  write(root .. "/test_sample.py", opts.sample or SAMPLE)
  write(root .. "/test_slow.py", SLOW)
  vim.cmd.cd(root)

  local project = { root = root }
  require("neotest").setup({
    adapters = {
      require("neotest-tryke")({
        tryke_command = opts.command or TRYKE,
        python = PYTHON,
        mode = mode,
      }),
    },
    quickfix = { enabled = false },
    -- Its state is shared between setups, so the second project would break it.
    state = { enabled = false },
    consumers = {
      e2e = function(client)
        project.client = client
        client.listeners.results = function(_, results, partial)
          if not partial then
            project.results = results
          end
        end
        return {}
      end,
    },
  })

  --- Set a breakpoint on `line` of `file`, in a window like a user would.
  function project.set_breakpoint(file, line)
    vim.cmd.edit(root .. "/" .. file)
    vim.api.nvim_win_set_cursor(0, { line, 0 })
    require("dap").set_breakpoint()
  end

  --- Start a run and return a function that waits for its final results,
  --- which neotest delivers to consumers after the run itself has returned.
  function project.start(file, strategy, env)
    project.results = nil
    local err
    nio.run(function()
      require("neotest").run.run({ root .. "/" .. file, strategy = strategy, env = env })
    end, function(ok, e)
      err = not ok and e or nil
    end)
    return function()
      wait_for("the run of " .. file, function()
        return err ~= nil or project.results ~= nil
      end)
      assert.is_nil(err)
    end
  end

  function project.status(id)
    return project.results[root .. "/" .. id].status
  end

  function project.pids()
    wait_for("the slow test to start", function()
      return vim.uv.fs_stat(root .. "/pids") ~= nil
    end)
    local f = assert(io.open(root .. "/pids"))
    local worker, server = f:read("*a"):match("(%d+) (%d+)")
    f:close()
    os.remove(root .. "/pids")
    return tonumber(worker), tonumber(server)
  end

  return project
end

local function alive(pid)
  return vim.uv.kill(pid, 0) == 0
end

describe("a tryke.toml-only project", function()
  after_each(function()
    require("neotest-tryke.server").stop_server()
  end)

  for _, mode in ipairs({ "direct", "server" }) do
    it("reports a passing and a failing test in " .. mode .. " mode", function()
      local project = open_project(mode)
      project.start("test_sample.py")()
      assert.equal("passed", project.status("test_sample.py::passes"))
      assert.equal("failed", project.status("test_sample.py::fails"))
    end)
  end

  it("runs in server mode when Neovim is opened in a subdirectory", function()
    local project = open_project("server", { dir = "tests" })
    project.start("test_sample.py")()
    assert.equal("passed", project.status("test_sample.py::passes"))
  end)

  it("leaves no run behind when the server cannot start", function()
    local project = open_project("server", { command = "tryke-does-not-exist" })
    project.start("test_sample.py")()
    assert.equal("skipped", project.status("test_sample.py::passes"))
    assert.same({}, project.client:running_positions())
  end)

  it("runs each project's own tests after switching projects", function()
    local first = open_project("server")
    first.start("test_sample.py")()
    assert.equal("passed", first.status("test_sample.py::passes"))

    -- Same test IDs with the opposite outcomes.
    local swapped = SAMPLE:gsub("passes", "tmp"):gsub("fails", "passes"):gsub("tmp", "fails")
    local second = open_project("server", { sample = swapped })
    second.start("test_sample.py")()
    assert.equal("failed", second.status("test_sample.py::passes"))
    assert.equal("passed", second.status("test_sample.py::fails"))
  end)

  it("lets a run finish before switching to another project", function()
    local first = open_project("server")
    write(first.root .. "/hold", "")
    local wait_first = first.start("test_slow.py")
    local worker = first.pids()

    local second = open_project("server")
    local wait_second = second.start("test_sample.py")
    vim.wait(1500, function()
      return second.results ~= nil
    end)
    assert.is_true(alive(worker), "the first project's test was interrupted")

    os.remove(first.root .. "/hold")
    wait_first()
    wait_second()
    assert.equal("passed", first.status("test_slow.py::slow"))
    assert.equal("passed", second.status("test_sample.py::passes"))
  end)

  it("starts one server when two runs switch projects together", function()
    local server = require("neotest-tryke.server")
    local first, second = vim.fn.tempname(), vim.fn.tempname()
    vim.fn.mkdir(first)
    vim.fn.mkdir(second)
    -- Records each server start before becoming tryke.
    local starts, command = vim.fn.tempname(), vim.fn.tempname()
    write(command, ('#!/bin/sh\necho started >>"%s"\nexec "%s" "$@"\n'):format(starts, TRYKE))
    vim.uv.fs_chmod(command, tonumber("755", 8))
    local cfg = { tryke_command = command, python = PYTHON }

    local errors, done = {}, 0
    local function ensure(root)
      nio.run(function()
        server.ensure_server(cfg, root)
      end, function(ok, err)
        done = done + 1
        if not ok then
          table.insert(errors, err)
        end
      end)
    end
    ensure(first)
    wait_for("the first server", function()
      return done == 1
    end)
    ensure(second)
    ensure(second)
    wait_for("both runs", function()
      return done == 3
    end)
    assert.same({}, errors)
    assert.is_true(server.is_running(second))
    assert.equal(2, #vim.fn.readfile(starts), "expected one server per project")
  end)

  it("stops a server-mode run without losing the server", function()
    local project = open_project("server")
    local hold = project.root .. "/hold"
    write(hold, "")

    local wait = project.start("test_slow.py")
    local worker, server = project.pids()
    nio.run(function()
      require("neotest").run.stop(project.root .. "/test_slow.py")
    end)
    wait()
    assert.is_false(alive(worker), "the cancelled test is still running")
    assert.equal("skipped", project.status("test_slow.py::slow"))

    os.remove(hold)
    project.start("test_slow.py")()
    local _, next_server = project.pids()
    assert.equal(server, next_server, "the server was restarted")
    assert.equal("passed", project.status("test_slow.py::slow"))
  end)
end)

describe("the dap strategy", function()
  local dap = require("dap")

  --- Listen as a debug adapter that never lets the debugger attach, and return
  --- its port. It stays silent, rejects `initialize`, or drops the connection
  --- while the client sets its breakpoints.
  local function faulty_adapter(fault)
    local listener = assert(vim.uv.new_tcp())
    assert(listener:bind("127.0.0.1", 0))
    listener:listen(1, function()
      local client = assert(vim.uv.new_tcp())
      listener:accept(client)
      listener:close()

      local function send(message)
        local body = vim.json.encode(message)
        client:write(("Content-Length: %d\r\n\r\n%s"):format(#body, body))
      end

      local handlers = {
        initialize = function(request)
          send({
            type = "response",
            request_seq = request.seq,
            command = "initialize",
            success = fault == "drops",
            message = "rejected",
            body = { supportsConfigurationDoneRequest = true },
          })
        end,
        attach = function()
          send({ type = "event", event = "initialized" })
        end,
        setBreakpoints = function()
          client:close()
        end,
      }

      local buffer = ""
      client:read_start(function(err, data)
        if err or not data then
          if not client:is_closing() then
            client:close()
          end
          return
        end
        buffer = buffer .. data
        while fault ~= "silent" and not client:is_closing() do
          local length, start = buffer:match("^Content%-Length: (%d+)\r\n\r\n()")
          if not length or #buffer < start + length - 1 then
            return
          end
          local request = vim.json.decode(buffer:sub(start, start + length - 1))
          buffer = buffer:sub(start + length)
          local handle = handlers[request.command]
          if handle then
            handle(request)
          end
        end
      end)
    end)
    return listener:getsockname().port
  end

  local function wait_for_stop()
    wait_for("the breakpoint", function()
      return dap.session() ~= nil and dap.session().current_frame ~= nil
    end)
    return dap.session().current_frame
  end

  local function wait_for_no_session()
    wait_for("the debug session to end", function()
      return dap.session() == nil
    end)
  end

  local notifications, original_notify
  before_each(function()
    notifications = {}
    original_notify = vim.notify
    vim.notify = function(message)
      table.insert(notifications, message)
    end
  end)

  local function notified(text)
    return table.concat(notifications, "\n"):find(text, 1, true) ~= nil
  end

  after_each(function()
    vim.notify = original_notify
    dap.clear_breakpoints()
    require("neotest-tryke.server").stop_server()
  end)

  for _, mode in ipairs({ "direct", "server" }) do
    it("stops at a breakpoint and reports the results in " .. mode .. " mode", function()
      local project = open_project(mode)
      project.set_breakpoint("test_sample.py", 6)
      local wait = project.start("test_sample.py", "dap")

      local frame = wait_for_stop()
      assert.equal("passes", frame.name)
      assert.equal(6, frame.line)
      assert.is_nil(project.results)

      dap.continue()
      wait()
      assert.equal("passed", project.status("test_sample.py::passes"))
      assert.equal("failed", project.status("test_sample.py::fails"))
      wait_for_no_session()
    end)
  end

  it("gives each run its own environment", function()
    local sample = [[
import os

from tryke import expect, test


@test
def has_mode():
    expect(os.environ.get("TRYKE_E2E_MODE")).to_equal("debug")
]]
    local project = open_project("direct", { sample = sample })
    local env = { TRYKE_E2E_MODE = "debug" }
    project.start("test_sample.py", "dap", env)()
    assert.equal("passed", project.status("test_sample.py::has_mode"))

    env.TRYKE_E2E_MODE = "other"
    project.start("test_sample.py", "dap", env)()
    assert.equal("failed", project.status("test_sample.py::has_mode"))

    env.TRYKE_E2E_MODE = "debug"
    project.start("test_sample.py", "dap", env)()
    assert.equal("passed", project.status("test_sample.py::has_mode"))

    project.start("test_sample.py", "dap")()
    assert.equal("failed", project.status("test_sample.py::has_mode"))
  end)

  it("stops the run while it is paused", function()
    local project = open_project("server")
    project.set_breakpoint("test_sample.py", 6)
    local wait = project.start("test_sample.py", "dap")
    wait_for_stop()

    nio.run(function()
      require("neotest").run.stop(project.root .. "/test_sample.py")
    end)
    wait()
    assert.equal("skipped", project.status("test_sample.py::passes"))
    wait_for_no_session()
  end)

  it("finishes the tests when the user disconnects", function()
    local project = open_project("server")
    project.set_breakpoint("test_sample.py", 6)
    local wait = project.start("test_sample.py", "dap")
    wait_for_stop()

    dap.disconnect({ terminateDebuggee = false })
    wait()
    assert.equal("passed", project.status("test_sample.py::passes"))
  end)

  it("keeps the results of both runs when one starts while the other is paused", function()
    local project = open_project("server")
    project.set_breakpoint("test_sample.py", 6)
    project.start("test_sample.py", "dap")
    wait_for_stop()

    local all = {}
    project.client.listeners.results = function(_, results, partial)
      if not partial then
        all = vim.tbl_extend("force", all, results)
      end
    end
    project.start("test_slow.py")
    vim.wait(1000)
    dap.continue()
    local passes, slow = project.root .. "/test_sample.py::passes", project.root .. "/test_slow.py::slow"
    wait_for("both runs", function()
      return all[passes] ~= nil and all[slow] ~= nil
    end)
    assert.equal("passed", all[passes].status)
    assert.equal("passed", all[slow].status)
  end)

  for _, case in ipairs({
    { "nothing listens", "dead port" },
    { "the adapter never answers", "silent" },
    { "the adapter rejects the client", "rejects" },
    { "the connection drops while setting breakpoints", "drops" },
  }) do
    local description, fault = case[1], case[2]
    it("stops the run when " .. description, function()
      local debugger = require("neotest-tryke.debugger")
      local timeout, attach = debugger._attach_timeout_ms, debugger.attach
      finally(function()
        debugger._attach_timeout_ms, debugger.attach = timeout, attach
      end)
      if fault == "silent" then
        debugger._attach_timeout_ms = 1000
      end
      -- Only the connection is faulty: a real worker waits for the debugger.
      local worker
      debugger.attach = function(dap_module, ready, opts)
        worker = ready.pid
        local port = fault == "dead port" and 1 or faulty_adapter(fault)
        return attach(dap_module, vim.tbl_extend("force", ready, { port = port }), opts)
      end
      local project = open_project("server")
      project.set_breakpoint("test_sample.py", 6)
      project.start("test_sample.py", "dap")()
      assert.equal("skipped", project.status("test_sample.py::passes"))
      assert.is_true(notified("could not attach the debugger"))
      assert.same({}, project.client:running_positions())
      wait_for_no_session()
      wait_for("the worker to exit", function()
        return not alive(worker)
      end)
    end)
  end

  it("says so when tryke cannot debug, and runs nothing", function()
    local server = require("neotest-tryke.server")
    local supports_debug = server.supports_debug
    finally(function()
      server.supports_debug = supports_debug
    end)
    server.supports_debug = function()
      return false
    end
    local project = open_project("server")
    project.start("test_sample.py", "dap")()
    assert.equal("skipped", project.status("test_sample.py::passes"))
    assert.is_true(notified("this version of tryke cannot debug tests"))
  end)

  it("says so when nvim-dap is not installed", function()
    local project = open_project("server")
    package.loaded.dap = nil
    package.preload.dap = function()
      error("module 'dap' not found")
    end
    project.start("test_sample.py", "dap")()
    package.preload.dap = nil
    package.loaded.dap = dap
    assert.is_true(notified("needs nvim-dap"))
  end)
end)
