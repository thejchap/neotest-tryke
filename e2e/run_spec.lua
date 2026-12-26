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
  write(root .. "/test_sample.py", SAMPLE)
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

  --- Start a run and return a function that waits for its final results,
  --- which neotest delivers to consumers after the run itself has returned.
  function project.start(file)
    project.results = nil
    local err
    nio.run(function()
      require("neotest").run.run(root .. "/" .. file)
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
