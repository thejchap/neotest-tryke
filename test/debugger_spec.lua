local debugger = require("neotest-tryke.debugger")

describe("debugger._build_config", function()
  local ready = { run_id = "r1", adapter = "debugpy", host = "127.0.0.1", port = 5678, pid = 1 }

  it("attaches to the address the server sent", function()
    assert.same({
      type = "tryke",
      request = "attach",
      name = "tryke: adds",
      connect = { host = "127.0.0.1", port = 5678 },
    }, debugger._build_config(ready, "adds", nil))
  end)

  it("adds the user's settings but keeps the address", function()
    local extra = { justMyCode = false, request = "launch", connect = { port = 1 } }
    local config = debugger._build_config(ready, "adds", extra)
    assert.is_false(config.justMyCode)
    assert.equal("attach", config.request)
    assert.same({ host = "127.0.0.1", port = 5678 }, config.connect)
  end)
end)
