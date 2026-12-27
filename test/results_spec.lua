local results = require("neotest-tryke.results")

describe("convert_result", function()
	it("maps passed", function()
		local r = results.convert_result({
			test = { name = "test_add" },
			outcome = { status = "passed" },
		})
		assert.equal("passed", r.status)
		assert.equal("test_add: passed", r.short)
		assert.is_nil(r.errors)
	end)

	it("collects every expected assertion line from a passed test", function()
		local r = results.convert_result({
			test = {
				name = "test_add",
				file_path = "tests/math.py",
				expected_assertions = {
					{ line = 8 },
					{ line = 7 },
					{ line = 8 },
				},
			},
			outcome = { status = "passed" },
		})
		assert.same({ 7, 8 }, r._passed_assertion_lines)
		assert.equal("tests/math.py", r._file_path)
	end)

	it("collects only executed non-failing assertions from a failed test", function()
		local r = results.convert_result({
			test = {
				name = "test_add",
				expected_assertions = {
					{ line = 4 },
					{ line = 5 },
					{ line = 6 },
				},
			},
			outcome = {
				status = "failed",
				detail = {
					executed_lines = { 4, 5 },
					assertions = {
						{
							expression = "expect(value).to_equal(2)",
							expected = "2",
							received = "1",
							line = 5,
						},
					},
				},
			},
		})
		assert.same({ 4 }, r._passed_assertion_lines)
	end)

	it("maps failed with assertions", function()
		local r = results.convert_result({
			test = { name = "test_sub" },
			outcome = {
				status = "failed",
				detail = {
					assertions = {
						{
							expression = "assert x == y",
							expected = "3",
							received = "5",
							line = 10,
						},
					},
				},
			},
		})
		assert.equal("failed", r.status)
		assert.equal("test_sub: failed", r.short)
		assert.equal(1, #r.errors)
		-- The inline diagnostic never carries the test name (it's already
		-- on the tree node the diagnostic attaches to). With no `name=`
		-- label recoverable from the expression, the message is the bare
		-- expected/received.
		assert.equal("expected 3, received 5", r.errors[1].message)
		assert.equal(9, r.errors[1].line)
	end)

	it("omits the expectation label from the inline diagnostic", function()
		-- Even with a `name=` label, the inline diagnostic is just
		-- expected/received. The label duplicates the expression that's
		-- already on the annotated line, so it only crowds the gutter.
		local r = results.convert_result({
			test = { name = "test_basic", display_name = "basic equality" },
			outcome = {
				status = "failed",
				detail = {
					assertions = {
						{
							expression = 'expect(1, name="1 equals itself").to_equal(2)',
							expected = "2",
							received = "1",
							line = 6,
						},
					},
				},
			},
		})
		assert.equal("expected 2, received 1", r.errors[1].message)
		assert.equal(5, r.errors[1].line)
	end)

	it("gives every assertion in a multi-expectation test a bare message", function()
		local r = results.convert_result({
			test = { name = "test_multi" },
			outcome = {
				status = "failed",
				detail = {
					assertions = {
						{
							expression = 'expect(a, name="a is two").to_equal(2)',
							expected = "2",
							received = "1",
							line = 4,
						},
						{
							expression = "expect(b).to_equal(3)",
							expected = "3",
							received = "4",
							line = 5,
						},
					},
				},
			},
		})
		assert.equal("expected 2, received 1", r.errors[1].message)
		assert.equal("expected 3, received 4", r.errors[2].message)
	end)

	it("omits any prefix when no expectation label is recoverable", function()
		local r = results.convert_result({
			test = { name = "test_sub" },
			outcome = {
				status = "failed",
				detail = {
					assertions = {
						{
							expression = "assert x == y",
							expected = "3",
							received = "5",
							line = 10,
						},
					},
				},
			},
		})
		assert.equal("expected 3, received 5", r.errors[1].message)
	end)

	it("maps failed with message only", function()
		local r = results.convert_result({
			test = { name = "test_err" },
			outcome = {
				status = "failed",
				detail = {
					message = "RuntimeError: boom",
					assertions = {},
				},
			},
		})
		assert.equal("failed", r.status)
		assert.equal(1, #r.errors)
		assert.equal("RuntimeError: boom", r.errors[1].message)
	end)

	it("appends traceback to message when emitted", function()
		local tb = 'Traceback (most recent call last):\n  File "/abs/proj/tests/m.py", line 6, in crashes\n    return a["k"]\nKeyError: \'k\'\n'
		local r = results.convert_result({
			test = { name = "crashes", file_path = "tests/m.py" },
			outcome = {
				status = "failed",
				detail = {
					message = "KeyError: 'k'",
					traceback = tb,
					assertions = {},
				},
			},
		})
		assert.equal("failed", r.status)
		assert.equal(1, #r.errors)
		assert.equal("KeyError: 'k'\n\n" .. tb, r.errors[1].message)
		assert.equal(5, r.errors[1].line)
	end)

	it("ignores empty traceback (assertion failures send '')", function()
		local r = results.convert_result({
			test = { name = "test_err", file_path = "tests/m.py" },
			outcome = {
				status = "failed",
				detail = {
					message = "RuntimeError: boom",
					traceback = "",
					assertions = {},
				},
			},
		})
		assert.equal(1, #r.errors)
		assert.equal("RuntimeError: boom", r.errors[1].message)
		assert.is_nil(r.errors[1].line)
	end)

	it("uses traceback alone when message is missing", function()
		local tb = 'Traceback (most recent call last):\n  File "/abs/proj/tests/m.py", line 9, in fn\n    raise ValueError\nValueError\n'
		local r = results.convert_result({
			test = { name = "fn", file_path = "tests/m.py" },
			outcome = {
				status = "failed",
				detail = {
					traceback = tb,
					assertions = {},
				},
			},
		})
		assert.equal(1, #r.errors)
		assert.equal(tb, r.errors[1].message)
		assert.equal(8, r.errors[1].line)
	end)

	it("does not pin a line for traceback frames in unrelated files", function()
		-- All frames are inside tryke's own worker/runtime, none in the
		-- user test file — line should remain unset so neotest renders
		-- the diagnostic at the position's default range.
		local tb = 'Traceback (most recent call last):\n  File "/abs/tryke/python/tryke/worker.py", line 42, in _run_test\n    raise RuntimeError\nRuntimeError\n'
		local r = results.convert_result({
			test = { name = "fn", file_path = "tests/m.py" },
			outcome = {
				status = "failed",
				detail = {
					message = "RuntimeError",
					traceback = tb,
					assertions = {},
				},
			},
		})
		assert.equal(1, #r.errors)
		assert.is_nil(r.errors[1].line)
	end)

	it("uses display_name when present", function()
		local r = results.convert_result({
			test = { name = "test_add", display_name = "basic addition" },
			outcome = { status = "passed" },
		})
		assert.equal("passed", r.status)
		assert.equal("basic addition: passed", r.short)
	end)

	it("falls back to name when display_name is nil", function()
		local r = results.convert_result({
			test = { name = "test_add" },
			outcome = { status = "passed" },
		})
		assert.equal("test_add: passed", r.short)
	end)

	it("falls back to name when display_name is vim.NIL (JSON null)", function()
		local r = results.convert_result({
			test = { name = "test_add", display_name = vim.NIL },
			outcome = { status = "passed" },
		})
		assert.equal("test_add: passed", r.short)
	end)

	it("maps skipped", function()
		local r = results.convert_result({
			test = { name = "test_skip" },
			outcome = { status = "skipped" },
		})
		assert.equal("skipped", r.status)
		assert.equal("test_skip: skipped", r.short)
	end)

	it("maps error to failed", function()
		local r = results.convert_result({
			test = { name = "test_boom" },
			outcome = { status = "error", detail = { message = "setup failed" } },
		})
		assert.equal("failed", r.status)
		assert.equal(1, #r.errors)
		assert.equal("setup failed", r.errors[1].message)
	end)

	it("maps x_failed to passed", function()
		local r = results.convert_result({
			test = { name = "test_xfail" },
			outcome = { status = "x_failed" },
		})
		assert.equal("passed", r.status)
	end)

	it("maps x_passed to failed", function()
		local r = results.convert_result({
			test = { name = "test_xpass" },
			outcome = { status = "x_passed" },
		})
		assert.equal("failed", r.status)
	end)

	it("maps todo to skipped", function()
		local r = results.convert_result({
			test = { name = "test_todo" },
			outcome = { status = "todo" },
		})
		assert.equal("skipped", r.status)
	end)

	it("attaches formatted output_text for the output panel", function()
		local r = results.convert_result({
			test = { name = "test_add", display_name = "basic addition" },
			outcome = { status = "passed" },
		})
		-- The adapter materialises `output_text` to the result's `output`
		-- file so `<leader>t o` shows readable diagnostics, not NDJSON.
		assert.is_string(r.output_text)
		assert.is_truthy(r.output_text:find("basic addition", 1, true))
		assert.is_truthy(r.output_text:find("passed", 1, true))
	end)
end)

describe("format_output", function()
	it("renders a passing test with a check and status", function()
		local text = results.format_output({
			test = { name = "test_add", display_name = "basic addition" },
			outcome = { status = "passed" },
		})
		assert.is_truthy(text:find("✓", 1, true))
		assert.is_truthy(text:find("basic addition", 1, true))
		assert.is_truthy(text:find("%[passed%]"))
	end)

	it("renders each assertion with expected and received", function()
		local text = results.format_output({
			test = { name = "test_calc", display_name = "arithmetic" },
			outcome = {
				status = "failed",
				detail = {
					assertions = {
						{
							expression = 'expect(x, name="x is two").to_equal(2)',
							expected = "2",
							received = "1",
							line = 6,
						},
						{
							expression = 'expect(y, name="y is three").to_equal(3)',
							expected = "3",
							received = "4",
							line = 7,
						},
					},
				},
			},
		})
		assert.is_truthy(text:find("✗", 1, true))
		assert.is_truthy(text:find("x is two", 1, true))
		assert.is_truthy(text:find("expected: 2", 1, true))
		assert.is_truthy(text:find("received: 1", 1, true))
		assert.is_truthy(text:find("y is three", 1, true))
		assert.is_truthy(text:find("at line 7", 1, true))
	end)

	it("recovers a positional `expect(<simple>, \"label\")` label in the panel", function()
		-- The inline diagnostic drops the label, but the output panel still
		-- titles each assertion with it, so `expect_label`'s positional-form
		-- recovery stays exercised.
		local text = results.format_output({
			test = { name = "test_basic", display_name = "basic equality" },
			outcome = {
				status = "failed",
				detail = {
					assertions = {
						{
							expression = 'expect(1, "1 equals itself").to_equal(2)',
							expected = "2",
							received = "1",
							line = 27,
						},
					},
				},
			},
		})
		assert.is_truthy(text:find("1 equals itself", 1, true))
	end)

	it("recovers a single-quoted name= label in the panel", function()
		local text = results.format_output({
			test = { name = "test_basic", display_name = "basic" },
			outcome = {
				status = "failed",
				detail = {
					assertions = {
						{
							expression = "expect(x, name='quoted label').to_equal(2)",
							expected = "2",
							received = "1",
							line = 4,
						},
					},
				},
			},
		})
		assert.is_truthy(text:find("quoted label", 1, true))
	end)

	it("renders exception message and traceback for non-assertion failures", function()
		local tb = 'Traceback (most recent call last):\n  File "m.py", line 6, in crashes\n    return a["k"]\nKeyError: \'k\'\n'
		local text = results.format_output({
			test = { name = "crashes", file_path = "tests/m.py" },
			outcome = {
				status = "failed",
				detail = { message = "KeyError: 'k'", traceback = tb },
			},
		})
		assert.is_truthy(text:find("KeyError: 'k'", 1, true))
		assert.is_truthy(text:find("in crashes", 1, true))
	end)

	it("includes captured test stdout and stderr", function()
		local text = results.format_output({
			test = { name = "test_noisy" },
			outcome = { status = "passed" },
			stdout = "printed to stdout\n",
			stderr = "printed to stderr\n",
		})
		assert.is_truthy(text:find("stdout:\nprinted to stdout", 1, true))
		assert.is_truthy(text:find("stderr:\nprinted to stderr", 1, true))
	end)

	it("falls back to the expression when the label is empty", function()
		-- `name=""` yields an empty (but truthy) label; the header should
		-- use the expression rather than render a blank "✗ ".
		local text = results.format_output({
			test = { name = "test_blank" },
			outcome = {
				status = "failed",
				detail = {
					assertions = {
						{
							expression = 'expect(x, name="").to_equal(2)',
							expected = "2",
							received = "1",
							line = 3,
						},
					},
				},
			},
		})
		assert.is_nil(text:find("✗ \n", 1, true))
		assert.is_truthy(text:find('expect(x, name="").to_equal(2)', 1, true))
	end)
end)

describe("build_id", function()
	it("builds id without groups", function()
		local id = results.build_id("/project", { file_path = "tests/math.py", name = "test_add" })
		assert.equal("/project/tests/math.py::test_add", id)
	end)

	it("builds id with single group", function()
		local id = results.build_id("/project", {
			file_path = "tests/math.py",
			name = "test_add",
			groups = { "Math" },
		})
		assert.equal("/project/tests/math.py::Math::test_add", id)
	end)

	it("builds id with nested groups", function()
		local id = results.build_id("/project", {
			file_path = "tests/math.py",
			name = "test_add",
			groups = { "Math", "addition" },
		})
		assert.equal("/project/tests/math.py::Math::addition::test_add", id)
	end)

	it("builds id with empty groups array", function()
		local id = results.build_id("/project", {
			file_path = "tests/math.py",
			name = "test_add",
			groups = {},
		})
		assert.equal("/project/tests/math.py::test_add", id)
	end)

	it("appends case_label suffix", function()
		local id = results.build_id("/project", {
			file_path = "tests/math.py",
			name = "square",
			case_label = "zero",
		})
		assert.equal("/project/tests/math.py::square[zero]", id)
	end)

	it("appends case_label with groups", function()
		local id = results.build_id("/project", {
			file_path = "tests/math.py",
			name = "square",
			groups = { "Math" },
			case_label = "two",
		})
		assert.equal("/project/tests/math.py::Math::square[two]", id)
	end)

	it("ignores vim.NIL case_label", function()
		local id = results.build_id("/project", {
			file_path = "tests/math.py",
			name = "test_add",
			case_label = vim.NIL,
		})
		assert.equal("/project/tests/math.py::test_add", id)
	end)
end)

describe("parse_output", function()
	it("parses single test_complete NDJSON line", function()
		local line = vim.json.encode({
			event = "test_complete",
			result = {
				test = { name = "test_add", file_path = "tests/math.py" },
				outcome = { status = "passed" },
			},
		})
		local r = results.parse_output(line, "/project")
		assert.is_not_nil(r["/project/tests/math.py::test_add"])
		assert.equal("passed", r["/project/tests/math.py::test_add"].status)
	end)

	it("parses multiple test_complete lines", function()
		local lines = {}
		for _, name in ipairs({ "test_a", "test_b" }) do
			table.insert(
				lines,
				vim.json.encode({
					event = "test_complete",
					result = {
						test = { name = name, file_path = "tests/foo.py" },
						outcome = { status = "passed" },
					},
				})
			)
		end
		local r = results.parse_output(table.concat(lines, "\n"), "/project")
		assert.is_not_nil(r["/project/tests/foo.py::test_a"])
		assert.is_not_nil(r["/project/tests/foo.py::test_b"])
	end)

	it("skips non-test_complete events", function()
		local lines = table.concat({
			vim.json.encode({ event = "run_start" }),
			vim.json.encode({
				event = "test_complete",
				result = {
					test = { name = "test_x", file_path = "tests/x.py" },
					outcome = { status = "passed" },
				},
			}),
			vim.json.encode({ event = "run_complete" }),
		}, "\n")
		local r = results.parse_output(lines, "/project")
		local count = 0
		for _ in pairs(r) do
			count = count + 1
		end
		assert.equal(1, count)
	end)

	it("handles empty output", function()
		local r = results.parse_output("", "/project")
		assert.same({}, r)
	end)

	it("handles invalid JSON lines gracefully", function()
		local lines = "not json\n{bad\n"
		local r = results.parse_output(lines, "/project")
		assert.same({}, r)
	end)

	it("keeps the other results when a line is damaged", function()
		local intact = vim.json.encode({
			event = "test_complete",
			result = {
				test = { name = "test_ok", file_path = "tests/x.py", groups = vim.NIL },
				outcome = { status = "failed", detail = { message = "boom", assertions = vim.NIL } },
			},
		})
		local damaged = {
			"42",
			"null",
			'{"event":"test_complete","result":null}',
			'{"event":"test_complete","result":{"test":null,"outcome":{"status":"passed"}}}',
			'{"event":"test_complete","result":{"test":{"name":null,"file_path":"tests/x.py"},"outcome":{"status":"passed"}}}',
			'{"event":"test_complete","result":{"test":{"name":"a","file_path":null},"outcome":{"status":"passed"}}}',
			'{"event":"test_complete","result":{"test":{"name":"b","file_path":"tests/x.py"}}}',
			'{"event":"test_complete","result":{"test":{"name":"c","file_path":"tests/x.py"},"outcome":{"status":null}}}',
		}
		for _, line in ipairs(damaged) do
			local r = results.parse_output(line .. "\n" .. intact, "/project")
			assert.same({ "/project/tests/x.py::test_ok" }, vim.tbl_keys(r), line)
			assert.equal("failed", r["/project/tests/x.py::test_ok"].status)
		end
	end)

	it("shows a failure whose assertion lacks fields", function()
		local lines = {}
		for i, assertion in ipairs({ "{}", '{"expression":null,"line":null,"expected":null,"received":null}' }) do
			table.insert(
				lines,
				('{"event":"test_complete","result":{"test":{"name":"t%d","file_path":"x.py"},"outcome":{"status":"failed","detail":{"assertions":[%s]}}}}'):format(
					i,
					assertion
				)
			)
		end
		local r = results.parse_output(table.concat(lines, "\n"), "/project")
		assert.equal("failed", r["/project/x.py::t1"].status)
		assert.equal("failed", r["/project/x.py::t2"].status)
	end)

	it("skips results with nil file_path", function()
		local line = vim.json.encode({
			event = "test_complete",
			result = {
				test = { name = "test_orphan" },
				outcome = { status = "passed" },
			},
		})
		local r = results.parse_output(line, "/project")
		assert.same({}, r)
	end)

	it("includes groups in result id", function()
		local line = vim.json.encode({
			event = "test_complete",
			result = {
				test = { name = "test_add", file_path = "tests/math.py", groups = { "Math", "addition" } },
				outcome = { status = "passed" },
			},
		})
		local r = results.parse_output(line, "/project")
		assert.is_not_nil(r["/project/tests/math.py::Math::addition::test_add"])
		assert.equal("passed", r["/project/tests/math.py::Math::addition::test_add"].status)
	end)

	it("includes case_label in result id", function()
		local line = vim.json.encode({
			event = "test_complete",
			result = {
				test = {
					name = "square",
					file_path = "tests/math.py",
					case_label = "zero",
				},
				outcome = { status = "passed" },
			},
		})
		local r = results.parse_output(line, "/project")
		assert.is_not_nil(r["/project/tests/math.py::square[zero]"])
		assert.equal("passed", r["/project/tests/math.py::square[zero]"].status)
	end)

	it("strips trailing slashes from root path", function()
		local line = vim.json.encode({
			event = "test_complete",
			result = {
				test = { name = "test_add", file_path = "tests/math.py" },
				outcome = { status = "passed" },
			},
		})
		local r = results.parse_output(line, "/project/")
		assert.is_not_nil(r["/project/tests/math.py::test_add"])
	end)
end)
