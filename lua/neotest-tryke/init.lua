local lib = require("neotest.lib")
local nio = require("nio")
local config = require("neotest-tryke.config")
local ts = require("neotest-tryke.treesitter")
local results_mod = require("neotest-tryke.results")
local assertion_signs = require("neotest-tryke.assertion_signs")
local server = require("neotest-tryke.server")
local log = require("neotest-tryke.logger")

local cfg = config.get()
log.set_level(cfg.log_level)

local function shell_escape(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

--- Materialise a converted result's formatted panel text (`output_text`,
--- produced by `results.format_output`) into a temp file and point
--- `result.output` at it, so the neotest output window (`<leader>t o`)
--- shows readable diagnostics instead of the raw NDJSON stream. Append
--- any output captured by the strategy (notably tryke's stderr logs in
--- direct mode) so replacing the output path does not discard it. Mutates
--- and returns the same table for call-site brevity. No-op when the result
--- carries no `output_text` (e.g. the synthetic "not run" skips).
local function materialize_output(converted, strategy_output)
  local text = converted.output_text
  if type(text) ~= "string" or text == "" then
    converted.output_text = nil
    return converted
  end
  if type(strategy_output) == "string" and strategy_output ~= "" then
    if text:sub(-1) ~= "\n" then
      text = text .. "\n"
    end
    text = text .. "\ntryke process output:\n" .. strategy_output
    if text:sub(-1) ~= "\n" then
      text = text .. "\n"
    end
  end
  local path = nio.fn.tempname()
  local ok, err = pcall(lib.files.write, path, text)
  if ok then
    converted.output = path
    converted.output_text = nil
  else
    -- Keep `output_text` if the write fails so the formatted diagnostics
    -- aren't silently lost, and surface why for debugging.
    log.warn("results: failed to write output panel file:", tostring(err))
  end
  return converted
end

local adapter = { name = "neotest-tryke" }

function adapter.root(dir)
  -- Same order as tryke: the nearest pyproject.toml is the project root, and
  -- a tryke.toml only marks the root when there is none.
  local root = lib.files.match_root_pattern("pyproject.toml")(dir)
    or lib.files.match_root_pattern("tryke.toml")(dir)
  if not root then
    return nil
  end
  if not ts.is_tryke_project(root) then
    return nil
  end
  return root
end

local excluded_dirs = {
  [".venv"] = true,
  ["venv"] = true,
  ["__pycache__"] = true,
  [".git"] = true,
  ["node_modules"] = true,
  [".mypy_cache"] = true,
  [".ruff_cache"] = true,
  ["target"] = true,
  [".tox"] = true,
}

--- Parse the `exclude = [...]` list out of tryke.toml, or out of
--- `[tool.tryke]` in pyproject.toml when there is no tryke.toml.
--- Mirrors `tryke_config::TrykeConfig::from_toml_str` in the Rust crate
--- so discovery in the plugin respects whatever the project has already
--- told the tryke CLI to skip (e.g. the 45K-line benchmark suites).
---@param root string
---@return string[]
local function parse_tryke_excludes(root)
  local f = io.open(root .. "/tryke.toml", "r")
  local is_tryke_toml = f ~= nil
  f = f or io.open(root .. "/pyproject.toml", "r")
  if not f then
    return {}
  end
  local content = f:read("*a")
  f:close()
  if is_tryke_toml then
    -- tryke.toml holds the same options at its top level.
    content = "[tool.tryke]\n\n" .. content
  end
  -- Anchor on `[tool.tryke]` and stop at the next `[section]` header (or
  -- end-of-file). `.-` is lazy so we grab only this section's body.
  local section = content:match("%[tool%.tryke%]%s*\n(.-)\n%[[%w_%.]+%]")
    or content:match("%[tool%.tryke%]%s*\n(.-)$")
  if not section then
    return {}
  end
  local raw = section:match("exclude%s*=%s*%[(.-)%]")
  if not raw then
    return {}
  end
  local list = {}
  for entry in raw:gmatch('"([^"]+)"') do
    table.insert(list, entry)
  end
  for entry in raw:gmatch("'([^']+)'") do
    table.insert(list, entry)
  end
  return list
end

local excludes_cache = {}

local function get_project_excludes(root)
  if root == nil then
    return {}
  end
  local cached = excludes_cache[root]
  if cached then
    return cached
  end
  local list = parse_tryke_excludes(root)
  excludes_cache[root] = list
  return list
end

function adapter.filter_dir(name, rel_path, root)
  if excluded_dirs[name] then
    return false
  end
  if rel_path ~= nil then
    for _, pattern in ipairs(get_project_excludes(root)) do
      if rel_path == pattern then
        return false
      end
    end
  end
  return true
end

function adapter.is_test_file(file_path)
  return ts.is_test_file(file_path)
end

function adapter.discover_positions(file_path)
  if not ts.is_test_file(file_path) then
    log.trace("discover_positions: skip (not a test file):", file_path)
    return nil
  end
  log.debug("discover_positions:", file_path, "mode =", cfg.discovery)
  if cfg.discovery == "cli" then
    local root = adapter.root(file_path)
    local ok, result = pcall(require("neotest-tryke.cli_discovery").discover, file_path, root, cfg)
    if ok then
      return result
    end
    log.warn(
      "discover_positions: cli discovery failed, falling back to treesitter:",
      tostring(result)
    )
  end
  return lib.treesitter.parse_positions(file_path, ts.query, {
    build_position = 'require("neotest-tryke.treesitter").build_position',
    position_id = ts.position_id,
    nested_tests = true,
  })
end

--- Build the argv and env that go to `tryke test` for a direct run.
---
--- Pure: no I/O, no neotest.lib touch, no nio scratch files. `root` is
--- passed in (rather than computed via `adapter.root`) so this helper
--- stays free of `lib.files` and is unit-testable without stubbing
--- neotest's loader.
---
---@param args  table  neotest.RunArgs (we only read `tree` and `extra_args`)
---@param current_cfg table  the resolved adapter config
---@param root  string?  workspace root for relativising paths
---@return string[]   argv  argv to spawn (`tryke test ...`)
---@return table|nil  env   env table to forward to the child
local function build_direct_argv(args, current_cfg, root)
  local tree = args.tree
  local position = tree:data()

  local command = { current_cfg.tryke_command, "test" }

  local function to_relative(abs_path)
    if root and abs_path:sub(1, #root) == root then
      return abs_path:sub(#root + 2)
    end
    return abs_path
  end

  if position.type == "test" then
    table.insert(command, to_relative(position.path))
    table.insert(command, "-k")
    table.insert(command, position._func_name or position.name)
  elseif position.type == "namespace" then
    table.insert(command, to_relative(position.path))
    local test_names = {}
    for _, pos in tree:iter() do
      if pos.type == "test" then
        table.insert(test_names, pos._func_name or pos.name)
      end
    end
    if #test_names > 0 then
      table.insert(command, "-k")
      table.insert(command, table.concat(test_names, " or "))
    end
  elseif position.type == "file" then
    table.insert(command, to_relative(position.path))
  elseif position.type == "dir" then
    table.insert(command, to_relative(position.path))
  end

  table.insert(command, "--reporter")
  table.insert(command, "json")

  if current_cfg.python then
    table.insert(command, "--python")
    table.insert(command, current_cfg.python)
  end

  if current_cfg.workers then
    table.insert(command, "--workers")
    table.insert(command, tostring(current_cfg.workers))
  end

  if current_cfg.fail_fast then
    table.insert(command, "--fail-fast")
  end

  for _, arg in ipairs(current_cfg.args) do
    table.insert(command, arg)
  end

  if args.extra_args then
    for _, arg in ipairs(args.extra_args) do
      table.insert(command, arg)
    end
  end

  -- Neotest forwards `env` onto the spawned process. Setting `TRYKE_LOG`
  -- here lights up both rust runtime logs and python worker logs on the
  -- child's stderr, which neotest surfaces in the run output panel.
  local env = current_cfg.tryke_log_level and { TRYKE_LOG = current_cfg.tryke_log_level } or nil

  return command, env
end

local function build_direct_spec(args)
  local position = args.tree:data()
  local root = adapter.root(position.path)
  local command, env = build_direct_argv(args, cfg, root)
  local results_path = nio.fn.tempname()
  lib.files.write(results_path, "")
  local stream_data, stop_stream = lib.files.stream_lines(results_path)

  -- Build shell command string for stdout redirection to bypass PTY corruption
  local cmd_parts = {}
  for _, arg in ipairs(command) do
    table.insert(cmd_parts, shell_escape(arg))
  end
  local cmd_str = table.concat(cmd_parts, " ")

  log.debug("build_direct_spec: command =", cmd_str)
  log.debug("build_direct_spec: results_path =", results_path)
  log.debug("build_direct_spec: cwd =", root)

  return {
    command = { "sh", "-c", cmd_str .. " > " .. shell_escape(results_path) },
    cwd = root,
    env = env,
    context = {
      root = root,
      results_path = results_path,
      stop_stream = stop_stream,
    },
    stream = function()
      return function()
        local lines = stream_data()
        local streamed = {}
        for _, line in ipairs(lines) do
          local ok, decoded = pcall(vim.json.decode, line)
          if ok and decoded and decoded.event == "test_complete" and decoded.result then
            local tryke_result = decoded.result
            local test = tryke_result.test
            if test.file_path then
              local id = results_mod.build_id(root, test)
              -- Interim streamed result — no `output` file here. Building it
              -- needs `nio.fn.tempname()`, which yields to the nio scheduler
              -- and is only legal inside neotest's async run context, not in
              -- this streaming callback. The output file is materialised once,
              -- in `adapter.results`, which neotest runs in that context.
              local converted = results_mod.convert_result(tryke_result)
              log.trace("stream: test_complete", id, "status =", converted.status)
              streamed[id] = converted
            end
          elseif ok and decoded and decoded.event == "discovery_warning" and decoded.warning then
            -- Tryke's discoverer flags shapes that silently degrade
            -- selective re-runs or watch-mode reloading (dynamic imports,
            -- `if __TRYKE_TESTING__:` blocks with elif/else clauses).
            -- Surface them so a missing test or stale watch result is
            -- traceable from the log instead of looking like a plugin bug.
            local w = decoded.warning
            log.warn(
              "discovery_warning:",
              w.kind or "<unknown>",
              "—",
              w.file_path or "<unknown>",
              ":",
              w.message or ""
            )
          elseif ok and decoded then
            log.trace("stream: event", decoded.event)
          end
        end
        return streamed
      end
    end,
  }
end

local function generate_run_id()
  return string.format("neotest-%d-%x", vim.fn.getpid(), vim.uv.hrtime())
end

--- Walk the tree under `position` and collect server-shaped test ids.
--- Discovery records ids as `{absolute_path}::{groups...}::{name[case_label]?}`
--- so they round-trip through neotest, but the tryke server's
--- `ids.contains(t.id())` filter compares against `TestItem::id()` which
--- is `{relative_path}::{name[case_label]?}` — *no* group segments. So
--- for namespaced tests (the `with t.describe(...)` pattern) we have
--- to drop both the absolute-path prefix and every intermediate group;
--- otherwise the server picks up zero tests and every tree test
--- silently degrades to "skipped: not run".
---
--- The leaf is `_func_name` when discovery synthesised a display name
--- (`@test("custom name")` and doctests both set this), otherwise
--- `name` — which already carries the `[case_label]` suffix for
--- parametrised cases.
local function to_server_id(pos, root)
  local relative = pos.path
  if root and relative:sub(1, #root + 1) == root .. "/" then
    relative = relative:sub(#root + 2)
  end
  return relative .. "::" .. (pos._func_name or pos.name)
end

local function collect_test_ids(tree, position, root)
  local ids = {}
  if position.type == "test" then
    table.insert(ids, to_server_id(position, root))
  else
    for _, pos in tree:iter() do
      if pos.type == "test" then
        table.insert(ids, to_server_id(pos, root))
      end
    end
  end
  return ids
end

--- Unique absolute paths of every test file in this run. Sent to the
--- server via `did_change` immediately before `run` so the server can
--- mark the worker pool dirty (and refresh discovery for these files)
--- synchronously on the same stdio session. Without this, a `run` that
--- arrives inside the FS watcher's 50ms debounce can dispatch against
--- workers whose `sys.modules` cache predates the just-completed save —
--- the user perceives flaky test outcomes that disagree with the buffer.
local function collect_test_file_paths(tree, position)
  local seen = {}
  local paths = {}
  local function add(path)
    if path and not seen[path] then
      seen[path] = true
      table.insert(paths, path)
    end
  end
  if position.type == "test" then
    add(position.path)
  else
    for _, pos in tree:iter() do
      if pos.type == "test" then
        add(pos.path)
      end
    end
  end
  return paths
end

local function should_restart_after_did_change(outcome)
  return outcome == server.DID_CHANGE.TIMEOUT or outcome == server.DID_CHANGE.ERROR
end

--- The project the server is running tests for, and its unfinished runs.
--- There is one server, so a run in another project waits for these.
local active_root = nil
local active_runs = 0

local function build_server_spec(args)
  local tree = args.tree
  local position = tree:data()
  local root = adapter.root(position.path)

  local test_ids = collect_test_ids(tree, position, root)
  local file_paths = collect_test_file_paths(tree, position)
  log.debug("build_server_spec: sending", #test_ids, "test id(s) to server")
  for _, tid in ipairs(test_ids) do
    log.trace("build_server_spec: test id =", tid)
  end

  local output_file = nio.fn.tempname()
  local run_id = generate_run_id()

  return {
    command = { "true" },
    cwd = root,
    context = {
      root = root,
      results_path = output_file,
    },
    strategy = function()
      -- neotest can only stop a run once it holds this process table, so the
      -- run itself happens in a task and `result` waits for it.
      local sent = false
      local stopped = false
      local finished = false
      local active = false
      local output_lines = {}
      local task = nio.run(function()
        while active_runs > 0 and active_root ~= root and not stopped do
          nio.sleep(50)
        end
        if stopped then
          assert(io.open(output_file, "w")):close()
          return 1
        end
        active = true
        active_root = root
        active_runs = active_runs + 1

        -- Spawning (or reusing) the stdio server IS the connection: the
        -- transport is the child process's stdin/stdout, so there is no
        -- separate connect step (tryke PR #148 removed the TCP listener).
        server.ensure_server(cfg, root)

        local streamed_results = {}

        -- Server broadcasts every run's notifications on a shared channel;
        -- drop anything tagged with a *different* run_id so a stale
        -- notification (the stdio session outlives each run) or a watcher
        -- rediscovery can't pollute our results.
        -- Notifications without a run_id (pre-0.0.19 servers predate PR #54)
        -- are accepted — this mirrors the tryke CLI's own client filter.
        local function for_this_run(msg)
          if not msg.params then
            return false
          end
          local notif_run_id = msg.params.run_id
          if notif_run_id == nil or notif_run_id == vim.NIL then
            return true
          end
          return notif_run_id == run_id
        end

        server.on_notification("test_complete", function(msg)
          if not for_this_run(msg) then
            return
          end
          local line = vim.json.encode({ event = "test_complete", result = msg.params.result })
          table.insert(output_lines, line)
          if msg.params.result then
            local tryke_result = msg.params.result
            local test = tryke_result.test
            if test.file_path then
              local id = results_mod.build_id(root, test)
              log.trace(
                "server: test_complete id =",
                id,
                "status =",
                tryke_result.outcome and tryke_result.outcome.status
              )
              -- Interim result only. The `output` file is materialised later
              -- in `adapter.results`; doing it here would call the async
              -- `nio.fn.tempname()` from this synchronous notification
              -- callback, which is not a valid nio async context.
              streamed_results[id] = results_mod.convert_result(tryke_result)
            end
          end
        end)

        server.on_notification("run_start", function(msg)
          if not for_this_run(msg) then
            return
          end
          local tests = msg.params.tests or {}
          log.debug("server: run_start — server picked up", #tests, "test(s)")
        end)

        -- The server flushes the RPC response BEFORE its `test_complete`
        -- and `run_complete` notifications, so `response_future.wait()` is
        -- not enough to guarantee the per-test outcomes have been
        -- received. Wait on `run_complete` separately — it's emitted last
        -- — and only then write the output file.
        local run_complete_event = nio.control.event()
        server.on_notification("run_complete", function(msg)
          if not for_this_run(msg) then
            return
          end
          run_complete_event.set()
        end)

        -- In-band signal: tell the server which files we just touched
        -- BEFORE sending the run, on the same stdio session. The server's
        -- ConnectionHandler reads + handles requests serially per
        -- session, so by the time `run` is read the `did_change`
        -- handler has already flipped the worker pool's dirty flag — the
        -- subsequent `execute_run` is guaranteed to restart workers
        -- before dispatch, eliminating the race where a worker serves a
        -- pre-save cached `sys.modules`. `send_did_change` is bounded
        -- and never blocks the run — every non-ACKED outcome (older
        -- server, timeout, malformed, error) falls through to the
        -- existing FS-watcher behaviour. Surface the outcome so users
        -- diagnosing flaky watch-mode results can tell which branch
        -- they hit just from the neotest-tryke log.
        if #file_paths > 0 then
          log.debug("server: sending did_change for", #file_paths, "file(s)")
          local outcome = server.send_did_change(file_paths)
          if outcome ~= server.DID_CHANGE.ACKED then
            log.warn(
              "server: did_change outcome =",
              outcome,
              "— run may race recent file changes"
            )
          end
          -- A timeout leaves the server processing `did_change` on its
          -- in-order session read loop; ERROR can mean the process exited
          -- while its response future was pending. In either case, sending
          -- `run` on the current stdio session can block or fail immediately.
          -- Restart first and let the run land on a fresh transport.
          if should_restart_after_did_change(outcome) then
            server.stop_server()
            server.ensure_server(cfg, root)
          end
          -- Older server doesn't know `did_change`. Without it, the
          -- server's `disc.tests()` cache is whatever its FS watcher last
          -- picked up — which may not include tests the user just added.
          -- The `run` we're about to send filters by `tests = [test_ids]`,
          -- and the server drops any id not in `disc.tests()`, so a
          -- stale-discovery server returns "0 tests run, every tree test
          -- skipped." Fall back to the always-supported `discover` method
          -- to force a full rediscover before sending `run`. Costlier than
          -- did_change (O(project files) vs O(changed files)) but it's
          -- per-run, not per-test, and dwarfed by the run itself.
          if outcome == server.DID_CHANGE.UNSUPPORTED then
            log.debug("server: falling back to discover for stale-server compat")
            local discover_future = server.send_request("discover", { root = root })
            discover_future.wait()
          end
        end

        local params = { run_id = run_id }
        if #test_ids > 0 then
          params.tests = test_ids
        end
        log.debug("server: sending run", run_id, "with", #test_ids, "test id(s)")

        -- pcall both the send and the wait: `send_request` errors
        -- synchronously if the server died between `ensure_server` and here
        -- (the stdio transport has no reconnect), and the pending future is
        -- failed if it dies mid-run. Treat either as a failed run instead of
        -- letting the error abort the strategy.
        local run_ok, response = pcall(function()
          if stopped then
            error("stopped before the run was sent", 0)
          end
          sent = true
          local response_future = server.send_request("run", params)
          return response_future.wait()
        end)
        if not run_ok then
          log.error("server: run failed —", tostring(response))
          response = nil
        end

        -- Bounded wait so a server that crashes before emitting
        -- `run_complete` can't hang the run forever; the response is
        -- already in hand, so the worst case is a missing per-test
        -- outcome that gets reported as "skipped: not run" downstream.
        -- Skip it entirely when the transport already died — the
        -- notification can never arrive.
        if run_ok and not run_complete_event.is_set() then
          nio.first({
            function()
              run_complete_event.wait()
            end,
            function()
              nio.sleep(2000)
            end,
          })
        end

        local f = io.open(output_file, "w")
        if f then
          for _, line in ipairs(output_lines) do
            f:write(line .. "\n")
          end
          f:close()
        end

        local exit_code = 0
        if response and response.result and response.result.summary then
          local summary = response.result.summary
          if summary.failed > 0 or summary.errors > 0 then
            exit_code = 1
          end
        elseif response and response.error then
          log.error("server: run rpc error:", response.error.message)
          exit_code = 1
        elseif not run_ok then
          exit_code = 1
        end

        return exit_code
      end, function()
        finished = true
        if active then
          active_runs = active_runs - 1
        end
      end)

      -- No per-run teardown: the stdio session is the server's lifetime,
      -- so "disconnecting" would kill the warm worker pool that server
      -- mode exists to keep. The process is reused by the next run and
      -- stopped on VimLeavePre.

      return {
        output = function()
          return output_file
        end,
        is_complete = function()
          return finished
        end,
        result = function()
          local ok, code = pcall(task.wait)
          if ok then
            return code
          end
          -- neotest only marks the run as finished when `result` returns, so
          -- report the failure here instead of raising it.
          log.error("server: run failed —", tostring(code))
          lib.notify("neotest-tryke: " .. tostring(code), vim.log.levels.ERROR)
          assert(io.open(output_file, "w")):close()
          return 1
        end,
        attach = function() end,
        stop = function()
          stopped = true
          if sent then
            server.cancel_run(run_id)
          end
        end,
        output_stream = function()
          local done = false
          return function()
            if done then
              return nil
            end
            done = true
            local lines = {}
            for _, line in ipairs(output_lines) do
              table.insert(lines, line)
            end
            return lines
          end
        end,
      }
    end,
  }
end

function adapter.build_spec(args)
  local position = args.tree and args.tree:data()
  log.info(
    "build_spec: mode =",
    cfg.mode,
    "position =",
    position and (position.type .. " " .. position.id) or "<unknown>"
  )
  if cfg.mode == "server" then
    return build_server_spec(args)
  end

  return build_direct_spec(args)
end

function adapter.results(spec, result, tree)
  if spec.context.stop_stream then
    spec.context.stop_stream()
  end

  local output_path = spec.context.results_path or result.output
  local root = spec.context.root

  log.info("results: exit code =", result.code, "output_path =", output_path, "root =", root)

  local content = lib.files.read(output_path)
  log.debug("results: raw output length =", content and #content or "nil")
  log.trace("results: raw output =", content and content:sub(1, 2000) or "nil")

  if not content or content == "" then
    log.warn("results: tryke produced no output — every tree test will be reported as skipped")
    local empty = {}
    for _, pos in tree:iter() do
      if pos.type == "test" then
        empty[pos.id] = { status = "skipped", short = pos.name .. ": not run" }
      end
    end
    assertion_signs.render(empty, root)
    return empty
  end

  local parsed = results_mod.parse_output(content, root)
  log.debug("results: parsed", vim.tbl_count(parsed), "ids from tryke output")
  local strategy_output = nil
  if type(result.output) == "string" and result.output ~= "" and result.output ~= output_path then
    strategy_output = lib.files.read(result.output)
  end
  for id in pairs(parsed) do
    -- Turn each result's formatted panel text into an `output` file so
    -- `<leader>t o` renders readable diagnostics rather than raw NDJSON,
    -- while retaining stderr captured separately by neotest's strategy.
    materialize_output(parsed[id], strategy_output)
    log.trace("results: parsed id", id, "status =", parsed[id].status)
  end

  local unmatched = {}
  for _, pos in tree:iter() do
    if pos.type == "test" then
      if not parsed[pos.id] then
        table.insert(unmatched, pos.id)
        parsed[pos.id] = {
          status = "skipped",
          short = pos.name .. ": not run",
        }
      end
    end
  end
  if #unmatched > 0 then
    log.warn(
      "results:",
      #unmatched,
      "tree test(s) had no matching tryke result — id format drift? sample:",
      unmatched[1]
    )
    log.debug("results: unmatched ids =", unmatched)
  end

  assertion_signs.render(parsed, root)
  return parsed
end

-- Internal helpers exposed for unit tests; not part of the neotest adapter
-- contract. Prefixed with `_` to keep them out of the public surface.
adapter._collect_test_ids = collect_test_ids
adapter._collect_test_file_paths = collect_test_file_paths
adapter._build_direct_argv = build_direct_argv
adapter._should_restart_after_did_change = should_restart_after_did_change

setmetatable(adapter, {
  __call = function(_, opts)
    cfg = config.get(opts)
    -- A new config can change `tryke_command`/`python`, invalidating any
    -- discovery snapshot collected under the old one.
    require("neotest-tryke.cli_discovery").reset()
    log.set_level(cfg.log_level)
    log.info(
      "setup:",
      "discovery =",
      cfg.discovery,
      "mode =",
      cfg.mode,
      "log_level =",
      cfg.log_level
    )
    return adapter
  end,
})

return adapter
