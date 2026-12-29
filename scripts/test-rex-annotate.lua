-- Run with: nvim --headless --noplugin -u NONE -i NONE -n -l scripts/test-rex-annotate.lua
local root = vim.fn.getcwd() .. "/rex/"
local core = dofile(root .. "annotate_core.lua")
local passed = 0
local function test(name, run)
  local ok, err = xpcall(run, debug.traceback)
  if not ok then error(name .. ": " .. tostring(err), 0) end
  passed = passed + 1
  print("PASS " .. name)
end
local function eq(expected, actual) assert(vim.deep_equal(expected, actual), vim.inspect(actual)) end
local function bounds_eq(expected, actual)
  eq(#expected, #actual)
  for i, value in ipairs(expected) do assert(math.abs(value - actual[i]) < 1e-10, vim.inspect(actual)) end
end

test("collect, edit, and remove notes without changing the original quote", function()
  local draft = core.draft("block:source")
  local id = draft:add("alpha\nbeta", "explain", { 1, 0, 2, 4 })
  eq("# Terminal annotations\n\n> alpha\n> beta\n\nFeedback: explain", draft:format())
  draft:edit(id, "why?\nplease clarify")
  eq("# Terminal annotations\n\n> alpha\n> beta\n\nFeedback:\n\n~~~\nwhy?\nplease clarify\n~~~", draft:format())
  draft:remove(id)
  eq("", draft:format())
end)

test("compact feedback keeps pairs and internal quote lines without a trailing linewise separator", function()
  local draft = core.draft("source")
  draft:add("é | first\n\n  second\n", "Yes", { mode = "V" })
  draft:add("other", "No\n~~~~\nExplain why", { mode = "v" })
  draft:add("last", "Done", { mode = "v" })
  eq("# Terminal annotations\n\n> é | first\n> \n>   second\n\nFeedback: Yes\n\n> other\n\nFeedback:\n\n~~~~~\nNo\n~~~~\nExplain why\n~~~~~\n\n> last\n\nFeedback: Done",
    draft:format())
  eq("é | first\n\n  second\n", draft.notes[1].quote)
end)

test("snapshot pagination uses byte offsets and a single blob, without trimming", function()
  local target = { session_id = "session:test", block_id = "block:source" }
  local snapshot = core.capture(function(method, args)
    eq(target.session_id, args.session_id)
    eq(target.block_id, args.block_id)
    if method == "com.superlogical.terminal.format" then
      eq(false, args.args.trim)
      eq(true, args.args.unwrap)
      return { content = "é  \n", id = 17, total = 9 }
    end
    eq("com.superlogical.terminal.blob_read", method)
    eq(17, args.args.id)
    eq(5, args.args.offset)
    return { data = "tail", id = 17, eof = true, total = 9 }
  end, target)
  eq("é  \ntail", snapshot)
end)

test("insertion targets the saved recognized foreground and sends exactly one paste", function()
  local process = { foreground = { pid = 42, name = "node", path = "/bin/node", argv0 = "pi" } }
  local identity = core.identity(process)
  eq("Pi", identity.agent)
  local events = {}
  core.insert(function(method, args)
    if method == "com.superlogical.terminal.process" then
      eq('{"args":{}}', vim.json.encode({ args = args.args }))
      return process
    end
    if method == "com.superlogical.terminal.modes" then
      return { modes = { { number = 2004, set = true } } }
    end
    eq("block.event", method)
    events[#events + 1] = args
    return {}
  end, { session_id = "session:test", block_id = "block:source" }, identity, "quote\ncomment")
  eq({ { session_id = "session:test", block_id = "block:source",
    event = { type = "paste", payload = { text = "quote\ncomment" } } } }, events)
end)

test("explicit Send submits paste and Enter atomically via terminal.input", function()
  local process = { foreground = { pid = 42, name = "node", path = "/bin/node", argv0 = "pi" } }
  local original = core.identity(process)
  local calls = {}
  core.send(function(method, args)
    if method == "com.superlogical.terminal.process" then return process end
    if method == "com.superlogical.terminal.modes" then return { modes = { { number = 2004, set = true } } } end
    calls[#calls + 1] = { method = method, args = args }
    return {}
  end, { session_id = "session:test", block_id = "block:source" }, original, "quote\ncomment")
  eq({
    {
      method = "com.superlogical.terminal.input",
      args = {
        session_id = "session:test",
        block_id = "block:source",
        args = {
          parts = {
            { paste = "quote\ncomment" },
            { key = "enter" },
          },
        },
      },
    },
  }, calls)
  -- Refuses atomic send when bracketed paste (mode 2004) is disabled.
  local nobp_calls = 0
  local nobp_ok, nobp_err = pcall(core.send, function(method)
    if method == "com.superlogical.terminal.process" then return process end
    if method == "com.superlogical.terminal.modes" then return { modes = { { number = 2004, set = false } } } end
    nobp_calls = nobp_calls + 1
    return {}
  end, { session_id = "session:test", block_id = "block:source" }, original, "quote\ncomment")
  eq(false, nobp_ok)
  eq(0, nobp_calls)
  assert(tostring(nobp_err):find("bracketed paste", 1, true))
  local sent
  core.send(function(method)
    if method == "com.superlogical.terminal.process" then return process end
    error("Pi send must use its explicit bridge callback")
  end, { session_id = "session:test", block_id = "block:source" }, original, "payload", function(payload)
    sent = payload
  end)
  eq("payload", sent)
end)

test("reply picker shows relative time and preview without IDs or absolute dates, then opens exact text", function()
  local view = dofile(root .. "annotate_view.lua")
  local target = { session_id = "session:test", block_id = "block:source" }
  local quits = 0
  local services = { quit = function() quits = quits + 1 end }
  local picker = view.pick_replies({
    { id = "private-old-id", hash = "deadbeef", timestamp = "invalid timestamp", text = "older reply\nsecond line" },
    { id = "private-latest-id", hash = "facefeed", timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 125),
      text = "latest exact reply\nwith Unicode é and pipes |" },
  }, target, services)
  local lines = vim.api.nvim_buf_get_lines(picker.picker, 0, -1, false)
  eq("  Time │ Notes │ Reply", lines[2])
  eq("    2m │       │ latest exact reply", lines[3])
  eq("     ? │       │ older reply", lines[4])
  assert(not table.concat(lines, "\n"):find("PI REPLIES", 1, true))
  assert(not table.concat(lines, "\n"):find("private-latest-id", 1, true))
  assert(not table.concat(lines, "\n"):find("deadbeef", 1, true))
  assert(not table.concat(lines, "\n"):find("%d%d%d%d%-", 1))
  assert(vim.wo[0].winbar:find("PI REPLIES", 1, true))
  local picker_options = {
    wrap = vim.wo[0].wrap,
    number = vim.wo[0].number,
    cursorline = vim.wo[0].cursorline,
    winbar = vim.wo[0].winbar,
    statusline = vim.wo[0].statusline,
  }
  local selected_cursor = vim.api.nvim_win_get_cursor(0)
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  local session = picker.editor
  assert(session)
  eq({ "latest exact reply", "with Unicode é and pipes |" }, vim.api.nvim_buf_get_lines(session.source, 0, -1, false))
  eq(true, vim.wo[0].wrap)
  vim.fn.feedkeys(vim.keycode("<C-w>"), "xt")
  eq(false, vim.wo[0].wrap)
  assert(vim.wo[0].statusline:find("nowrap", 1, true))
  vim.fn.feedkeys(vim.keycode("<C-w>"), "xt")
  eq(true, vim.wo[0].wrap)
  assert(vim.wo[0].statusline:find(" · wrap ", 1, true))
  local help
  for _, window in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local help_buf = vim.api.nvim_win_get_buf(window)
    if help_buf ~= session.source and help_buf ~= picker.picker then
      help = table.concat(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), "\n")
    end
  end
  assert(help and help:find("Esc list", 1, true))
  assert(help:find("Ctrl+W wrap", 1, true))
  local back = vim.fn.maparg("<Esc>", "n", false, true)
  eq(1, back.buffer)
  assert(type(back.callback) == "function")

  vim.fn.feedkeys(vim.keycode("<Esc>"), "xt")
  eq(picker.picker, vim.api.nvim_get_current_buf())
  eq(selected_cursor, vim.api.nvim_win_get_cursor(0))
  eq(picker_options.wrap, vim.wo[0].wrap)
  eq(picker_options.number, vim.wo[0].number)
  eq(picker_options.cursorline, vim.wo[0].cursorline)
  eq(picker_options.winbar, vim.wo[0].winbar)
  eq(picker_options.statusline, vim.wo[0].statusline)
  eq(false, vim.api.nvim_buf_is_valid(session.source))
  eq(0, quits)
  vim.fn.feedkeys("q", "xt")
  eq(1, quits)
  vim.api.nvim_buf_delete(picker.picker, { force = true })
end)

test("last-opened reply is per conversation and frozen until the picker is reopened", function()
  local view = dofile(root .. "annotate_view.lua")
  local state = vim.fn.tempname()
  local function open(agent, conversation, ids)
    local replies = vim.tbl_map(function(id) return { id = id, text = "Reply " .. id } end, ids)
    return view.pick_replies(replies, { block_id = "b" }, {}, agent, conversation, state)
  end
  local function markers(picker)
    local namespace = vim.api.nvim_create_namespace("rex-annotate-picker-last-opened")
    return vim.tbl_map(function(mark)
      eq(true, mark[4].virt_lines_above)
      eq("── Last opened ──", mark[4].virt_lines[1][1][1])
      return vim.api.nvim_buf_get_lines(picker.picker, mark[2], mark[2] + 1, false)[1]
    end, vim.api.nvim_buf_get_extmarks(picker.picker, namespace, 0, -1, { details = true }))
  end
  local function close(picker) vim.api.nvim_buf_delete(picker.picker, { force = true }) end
  local ok, err = pcall(function()
    local picker = open("Pi", "thread", { "A", "B" })
    eq({}, markers(picker))
    close(picker)
    picker = open("Pi", "thread", { "A", "B", "C", "D" })
    eq({ "     ? │       │ Reply B" }, markers(picker))
    eq(6, vim.api.nvim_buf_line_count(picker.picker))
    for _, row in ipairs({ 3, 6, 5 }) do
      assert(picker.select(row):close(false, true))
      eq({ "     ? │       │ Reply B" }, markers(picker))
    end
    close(picker)
    picker = open("Pi", "thread", { "A", "B", "C", "D" })
    eq({ "     ? │       │ Reply D" }, markers(picker))
    close(picker)
    for _, scope in ipairs({ {"Pi", "other"}, {"Codex", "thread"}, {"Pi", "thread"} }) do
      picker = open(scope[1], scope[2], { "A", "B" })
      eq({}, markers(picker)) -- Other conversations/agents and absent replies never match.
      close(picker)
    end
  end)
  vim.fn.delete(state, "rf")
  assert(ok, err)
end)

test("notes across replies survive Back and preview and insert as one draft", function()
  local view = dofile(root .. "annotate_view.lua")
  local quits, inserted = 0, nil
  local picker = view.pick_replies({ { text = "older" }, { text = "newest" } },
    { block_id = "b" }, {
      insert_requires_confirmation = false,
      insert = function(payload) inserted = payload end,
      quit = function() quits = quits + 1 end,
    })
  local function note_marks()
    local ns = vim.api.nvim_get_namespaces()["rex-annotate-picker-notes"]
    return vim.tbl_map(function(mark) return { mark[2], mark[4].virt_text[1][1] } end,
      vim.api.nvim_buf_get_extmarks(picker.picker, ns, 0, -1, { details = true }))
  end
  eq({}, note_marks())
  local older = picker.select(4)
  local range = { 1, 0, 1, 5, mode = "v" }
  local id = older.draft:add("older", "second", range)
  local extra = older.draft:add("older", "extra", range)
  assert(older:close(false, true))
  eq({ { 3, "    2" } }, note_marks())
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  vim.fn.feedkeys("m", "xt")
  local manager = vim.api.nvim_get_current_buf()
  eq({ "Reply 2 · [" .. id .. "] L1:1  second", "Reply 2 · [" .. extra .. "] L1:1  extra" },
    vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys("jxxq", "xt")
  eq(picker.picker, vim.api.nvim_get_current_buf())
  eq(false, vim.api.nvim_buf_is_valid(manager))
  eq({ 4, 0 }, vim.api.nvim_win_get_cursor(0))
  eq({ { 3, "    1" } }, note_marks())
  assert(vim.wo[0].statusline:find("1 note ·", 1, true))
  vim.fn.feedkeys("m" .. vim.keycode("<CR>"), "xt")
  eq({ "second" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  eq({ "Reply 2 · [" .. id .. "] L1:1  second" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys("xxq", "xt")
  eq(picker.picker, vim.api.nvim_get_current_buf())
  eq({}, note_marks())
  older = picker.select(4)
  older.draft:add("older", "second", range)
  assert(older:close(false, true))
  local newest = picker.select(3)
  eq(0, #newest.draft.notes)
  newest.draft:add("newest", "first", { 1, 0, 1, 6, mode = "v" })
  assert(newest:close(false, true))
  eq({ { 2, "    1" }, { 3, "    1" } }, note_marks())
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.fn.feedkeys("m", "xt")
  eq({ "Reply 1 · [1] L1:1  first", "Reply 2 · [3] L1:1  second" },
    vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys("j" .. vim.keycode("<CR><Esc>") .. "gg0Cedited" .. vim.keycode("<CR>") .. "q", "xt")
  eq({ 3, 0 }, vim.api.nvim_win_get_cursor(0))
  eq(picker.picker, vim.api.nvim_get_current_buf())

  local original_confirm = vim.fn.confirm
  vim.fn.confirm = function(message) eq("Discard unfinished annotations?", message); return 1 end
  local quit = vim.api.nvim_get_autocmds({ event = "QuitPre", buffer = picker.picker })[1]
  local ok, err = pcall(quit.callback)
  vim.fn.confirm = original_confirm
  assert(not ok and tostring(err):find("Annotations kept open", 1, true))

  local payload = "Feedback on your previous replies:\n\n## Reply 1\n\n> newest\n\nFeedback: first"
    .. "\n\n## Reply 2\n\n> older\n\nFeedback: edited"
  local cursor = vim.api.nvim_win_get_cursor(0)
  vim.fn.feedkeys("p", "xt")
  eq(payload, table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"))
  vim.fn.feedkeys(vim.keycode("<Esc>"), "xt")
  eq(picker.picker, vim.api.nvim_get_current_buf())
  eq(cursor, vim.api.nvim_win_get_cursor(0))
  vim.fn.feedkeys("p", "xt")
  local preview = vim.api.nvim_get_current_buf()
  vim.fn.feedkeys(vim.keycode("<S-CR>"), "xt")
  eq(payload, inserted)
  eq(1, quits)
  vim.api.nvim_buf_delete(preview, { force = true })
  vim.api.nvim_buf_delete(picker.picker, { force = true })
end)

test("picker Ctrl+Enter sends all notes only when present, retaining the draft on failure", function()
  local view = dofile(root .. "annotate_view.lua")
  local sent, quits = {}, 0
  local picker = view.pick_replies({ { text = "older" }, { text = "newest" } }, { block_id = "b" }, {
    send = function(payload)
      sent[#sent + 1] = payload
      if #sent == 1 then error("Agent not ready") end
    end,
    quit = function() quits = quits + 1 end,
  })
  local send = vim.keycode("<C-CR>")
  vim.fn.feedkeys(send, "xt")
  eq(0, #sent)
  for row, quote in pairs({ [3] = "newest", [4] = "older" }) do
    local session = picker.select(row)
    session.draft:add(quote, "note", { 1, 0, 1, #quote, mode = "v" })
    assert(session:close(false, true))
  end
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.fn.feedkeys(send, "xt")
  eq(0, quits)
  eq(picker.picker, vim.api.nvim_get_current_buf())
  assert(sent[1]:find("> newest", 1, true) and sent[1]:find("> older", 1, true))
  vim.fn.feedkeys(send, "xt")
  eq(2, #sent)
  eq(sent[1], sent[2])
  eq(1, quits)
  vim.api.nvim_buf_delete(picker.picker, { force = true })
end)

test("reply picker supports another agent title and human-friendly future timestamps", function()
  local view = dofile(root .. "annotate_view.lua")
  local future = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() + 125)
  local picker = view.pick_replies({ { id = "hidden-id", timestamp = future, text = "future preview" } },
    { block_id = "b" }, {}, "Claude Code")
  local lines = vim.api.nvim_buf_get_lines(picker.picker, 0, -1, false)
  eq("   +2m │       │ future preview", lines[3])
  assert(not lines[3]:find("hidden-id", 1, true))
  assert(vim.wo[0].winbar:find("Claude Code REPLIES", 1, true))
  vim.api.nvim_buf_delete(picker.picker, { force = true })
end)

test("reply time column stays fixed across compact units and Unicode previews", function()
  local view = dofile(root .. "annotate_view.lua")
  local cases = {
    { 2, "now" }, { 120, "2m" }, { 15 * 3600, "15h" }, { 7 * 86400, "7d" },
    { 60 * 86400, "2mo" }, { 2 * 365 * 86400, "2y" }, { -7200, "+2h" },
  }
  local replies = {}
  local now = os.time()
  for _, case in ipairs(cases) do
    replies[#replies + 1] = { timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ", now - case[1]), text = "猫 preview" }
  end
  local picker = view.pick_replies(replies, { block_id = "b" }, {})
  local lines = vim.api.nvim_buf_get_lines(picker.picker, 0, -1, false)
  for index, case in ipairs(cases) do
    local row = lines[#lines - index + 1]
    eq(string.format("%6s │       │ 猫 preview", case[2]), row)
    eq(17, vim.fn.strdisplaywidth(row:sub(1, row:find("猫", 1, true) - 1)))
  end
  vim.api.nvim_buf_delete(picker.picker, { force = true })
end)

test("explicit Send needs no typed confirmation and closes only after success", function()
  local view = dofile(root .. "annotate_view.lua")
  local sent, quit = {}, 0
  local session = view.open("alpha beta", { block_id = "b" }, {
    send = function(payload) sent[#sent + 1] = payload end,
    quit = function() quit = quit + 1 end,
  })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("v4l" .. vim.keycode("<CR>") .. "comment" .. vim.keycode("<CR>"), "xt")
  local input = vim.fn.input
  vim.fn.input = function() error("Send must not request typed confirmation") end
  vim.fn.feedkeys(vim.keycode("<C-CR>"), "xt")
  vim.fn.input = input
  eq(1, #sent)
  assert(sent[1]:find("comment", 1, true))
  eq(1, quit)
  eq(false, vim.api.nvim_buf_is_valid(session.source))
end)

test("Pi draft insertion skips confirmation and auto-closes only after success", function()
  local view = dofile(root .. "annotate_view.lua")
  local inserted, quit = nil, 0
  local session = view.open("alpha beta", { block_id = "b" }, {
    insert_requires_confirmation = false,
    insert = function(payload) inserted = payload end,
    quit = function() quit = quit + 1 end,
  })
  local confirm = vim.fn.confirm
  vim.fn.confirm = function() error("Pi draft insertion should not ask for confirmation") end
  local ok, err = pcall(vim.fn.feedkeys, "v4l" .. vim.keycode("<CR>") .. "why" .. vim.keycode("<CR>") .. vim.keycode("<S-CR>"), "xt")
  vim.fn.confirm = confirm
  assert(ok, err)
  assert(inserted:find("Feedback: why", 1, true))
  eq(1, quit)
  eq(false, vim.api.nvim_buf_is_valid(session.source))
end)

test("failed insert and Send retain notes and leave the overlay open", function()
  local view = dofile(root .. "annotate_view.lua")
  local quit = 0
  local session = view.open("alpha", { block_id = "b" }, {
    insert_requires_confirmation = false,
    insert = function() error("insert failed") end,
    send = function() error("send failed") end,
    quit = function() quit = quit + 1 end,
  })
  session.draft:add("alpha", "keep this note", { 1, 0, 1, 5 })
  local payload = session:payload()
  vim.fn.feedkeys(vim.keycode("<S-CR><C-CR>"), "xt")
  eq(payload, session:payload())
  eq(true, vim.api.nvim_buf_is_valid(session.source))
  eq(0, quit)
  session:close(true)
end)

test("busy Pi leaves a retry hint without a hit-enter prompt and allows a manual retry", function()
  local view = dofile(root .. "annotate_view.lua")
  local attempts, quit = 0, 0
  local session = view.open("alpha", { block_id = "b" }, {
    insert_requires_confirmation = false,
    insert = function()
      attempts = attempts + 1
      if attempts == 1 then error("Pi is busy; wait for its editable prompt") end
    end,
    quit = function() quit = quit + 1 end,
  })
  session.draft:add("alpha", "keep this note", { 1, 0, 1, 5 })
  local payload = session:payload()
  vim.fn.feedkeys("p" .. vim.keycode("<S-CR>"), "xt")
  eq(1, attempts)
  eq(0, quit)
  eq(payload, session:payload())
  assert(vim.wo.statusline:find("Pi busy. Notes kept; retry when idle.", 1, true))
  assert(not vim.wo.statusline:find(".lua", 1, true))
  vim.fn.feedkeys(vim.keycode("<S-CR>"), "xt")
  eq(2, attempts)
  eq(1, quit)
end)

test("non-Pi insertion retains its editable-prompt confirmation", function()
  local view = dofile(root .. "annotate_view.lua")
  local inserted
  local session = view.open("alpha", { block_id = "b" }, { insert = function(payload) inserted = payload end })
  session.draft:add("alpha", "note", { 1, 0, 5 })
  local confirm = vim.fn.confirm
  local calls = 0
  vim.fn.confirm = function(message)
    calls = calls + 1
    assert(message:find("editable prompt", 1, true))
    return 1
  end
  local ok, err = pcall(vim.fn.feedkeys, vim.keycode("<S-CR>"), "xt")
  vim.fn.confirm = confirm
  assert(ok, err)
  eq(1, calls)
  eq(nil, inserted)
  assert(session:payload():find("Feedback: note", 1, true))
  session:close(true)
end)

test("Vim selection attaches the exact quote and multiline comment in the view", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("alpha beta\ngamma delta", { session_id = "session:test", block_id = "block:source" }, {})
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  -- Exercise selection, the real comment editor, and its save mapping in one input stream.
  vim.fn.feedkeys("v4l" .. vim.keycode("<CR>") .. "why?" .. vim.keycode("<S-CR>") .. "clarify" .. vim.keycode("<CR>"), "xt")
  eq("# Terminal annotations\n\n> alpha\n\nFeedback:\n\n~~~\nwhy?\nclarify\n~~~", session:payload())
  session:close(true)
end)

test("Markdown styling preserves reply bytes and fenced code takes precedence", function()
  local view = dofile(root .. "annotate_view.lua")
  local snapshot = "# Élan\n- bullet\n> quote\n````lua\n# not a heading\n```\n````\n## Back"
  local session = view.open(snapshot, { block_id = "b" }, {}, "REPLY", function() return true end)
  local ns = vim.api.nvim_get_namespaces()["rex-annotate-markdown"]
  local marks = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(session.source, ns, 0, -1, { details = true })) do
    local row, style = mark[2] + 1, mark[4].hl_group or mark[4].line_hl_group
    marks[row] = marks[row] or {}
    marks[row][style] = true
  end
  assert(marks[1].RexMarkdownHeading and marks[2].RexMarkdownMarker and marks[3].RexMarkdownQuote)
  assert(marks[5].RexMarkdownCode and not marks[5].RexMarkdownHeading)
  assert(marks[6].RexMarkdownCode and not marks[6].RexMarkdownMarker)
  assert(marks[8].RexMarkdownHeading)
  vim.fn.feedkeys("ggV" .. vim.keycode("<CR><C-y>"), "xt")
  assert(session:payload():find("> # Élan", 1, true))
  eq(snapshot, table.concat(vim.api.nvim_buf_get_lines(session.source, 0, -1, false), "\n"))
  session:close(true)
end)

test("Markdown reply decorates inline links, code, and tables without changing quotes", function()
  local view = dofile(root .. "annotate_view.lua")
  local first = "**[Rex](https://example.com/) avec `é猫`**"
  local snapshot = first .. "\n\n| Key | Action |\n| --- | --- |\n| `Enter` | Save |"
  local session = view.open(snapshot, { block_id = "b" }, {}, "REPLY", function() return true end)
  local ns = vim.api.nvim_get_namespaces()["rex-annotate-markdown"]
  local styles, hidden, aligned = {}, 0, false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(session.source, ns, 0, -1, { details = true })) do
    local details = mark[4]
    if mark[2] == 0 then
      styles[details.hl_group] = true
      if details.hl_group == "Comment" then hidden = hidden + 1 end
    elseif details.virt_text_pos == "inline" then aligned = true end
  end
  assert(styles.RexMarkdownLink and styles.RexMarkdownBold and styles.RexMarkdownInlineCode)
  assert(hidden >= 6 and aligned)
  eq(0, vim.wo.conceallevel)
  eq(true, vim.wo.linebreak)
  eq(true, vim.wo.breakindent)
  vim.fn.feedkeys("ggV" .. vim.keycode("<CR><C-y>"), "xt")
  assert(session:payload():find(first, 1, true))
  eq(snapshot, table.concat(vim.api.nvim_buf_get_lines(session.source, 0, -1, false), "\n"))
  session:close(true)
end)

test("annotated spans use exact UTF-8 byte ranges and linewise ranges include newline", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("é猫 tail\nsecond\nlast", { block_id = "b" }, {})
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("vl" .. vim.keycode("<CR>") .. "unicode" .. vim.keycode("<CR>"), "xt")
  eq({ 1, 0, 1, 5 }, vim.list_slice(session.draft.notes[1].range, 1, 4))
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.fn.feedkeys("V" .. vim.keycode("<CR>") .. "linewise" .. vim.keycode("<CR>"), "xt")
  eq({ 2, 0, 3, 0 }, vim.list_slice(session.draft.notes[2].range, 1, 4))
  assert(session:payload():find("> second\n\nFeedback: linewise", 1, true))
  local spans = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(session.source, session.namespace, 0, -1, { details = true })) do
    if mark[4].hl_group then spans[#spans + 1] = mark end
  end
  eq(2, #spans)
  eq({ 0, 0, 0, 5, "RexAnnotationComment" }, { spans[1][2], spans[1][3], spans[1][4].end_row,
    spans[1][4].end_col, spans[1][4].hl_group })
  eq({ 1, 0, 2, 0, "RexAnnotationComment" }, { spans[2][2], spans[2][3], spans[2][4].end_row,
    spans[2][4].end_col, spans[2][4].hl_group })
  session:close(true)
end)

test("comment displays the exact read-only quote and saves Yes or No without delivery", function()
  local view = dofile(root .. "annotate_view.lua")
  local deliveries = 0
  local function deliver() deliveries = deliveries + 1 end
  local session = view.open("é猫 tail\nsecond\nthird\nfourth\nfifth", { block_id = "b" },
    { copy = deliver, insert = deliver, send = deliver })
  local base_windows = #vim.api.nvim_list_wins()
  vim.fn.feedkeys("ggVjjjj" .. vim.keycode("<CR><Esc>"), "xt")
  local modal, quote, quote_win = vim.api.nvim_get_current_win()
  for _, candidate in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(candidate).relative ~= "" and candidate ~= modal then
      quote, quote_win = vim.api.nvim_win_get_buf(candidate), candidate
    end
  end
  assert(quote)
  eq({ "é猫 tail", "second", "third", "fourth", "fifth" }, vim.api.nvim_buf_get_lines(quote, 0, -1, false))
  eq(false, vim.bo[quote].modifiable)
  eq({ "" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  local width, height = vim.o.columns, vim.o.lines
  vim.o.columns, vim.o.lines = 34, 16
  vim.api.nvim_exec_autocmds("VimResized", {})
  eq(30, vim.api.nvim_win_get_width(modal))
  eq(30, vim.api.nvim_win_get_width(quote_win))
  local function topline() return vim.api.nvim_win_call(quote_win, function() return vim.fn.line("w0") end) end
  eq(1, topline())
  vim.fn.feedkeys(vim.keycode("<PageDown>"), "xt")
  assert(topline() > 1, "quote must scroll independently")
  eq(modal, vim.api.nvim_get_current_win())
  vim.o.columns, vim.o.lines = width, height
  vim.api.nvim_exec_autocmds("VimResized", {})
  vim.fn.feedkeys(vim.keycode("<C-y>"), "xt")
  eq(base_windows, #vim.api.nvim_list_wins())
  eq(false, vim.api.nvim_buf_is_valid(quote))
  vim.fn.feedkeys("ggvl" .. vim.keycode("<CR><C-n>"), "xt")
  assert(session:payload():find("Feedback: Yes", 1, true))
  assert(session:payload():find("> é猫\n\nFeedback: No", 1, true))
  eq(0, deliveries)
  session:close(true)
end)

test("jump follows document order, wraps, and edits the jumped note even at a shared start", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("αβ gamma\nmiddle\nlast", { block_id = "b" }, {})
  vim.fn.feedkeys("G" .. vim.keycode("<CR><C-y>"), "xt")
  vim.fn.feedkeys("ggvl" .. vim.keycode("<CR><C-n>"), "xt")
  vim.fn.feedkeys("ggvwl" .. vim.keycode("<CR><C-y>"), "xt")
  vim.fn.feedkeys("G0N", "xt")
  eq({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
  vim.fn.feedkeys(vim.keycode("<C-e>") .. vim.keycode("<Esc>"), "xt")
  eq({ "Yes" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys("0Cchanged" .. vim.keycode("<CR>"), "xt")
  vim.fn.feedkeys("N", "xt")
  eq({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
  vim.fn.feedkeys(vim.keycode("<C-e>") .. vim.keycode("<Esc>"), "xt")
  eq({ "No" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys("qN", "xt")
  eq({ 3, 0 }, vim.api.nvim_win_get_cursor(0))
  vim.fn.feedkeys("n", "xt")
  eq({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
  assert(session:payload():find("Feedback: changed", 1, true))
  local base_windows = #vim.api.nvim_list_wins()
  vim.fn.feedkeys(vim.keycode("<C-e>") .. vim.keycode("<Esc>"), "xt")
  eq(base_windows + 2, #vim.api.nvim_list_wins())
  session:close(true)
  eq(base_windows - 1, #vim.api.nvim_list_wins())
end)

test("note colors pair each quote and label, update on edit, and leave Visual alone", function()
  local view = dofile(root .. "annotate_view.lua")
  local visual = vim.api.nvim_get_hl(0, { name = "Visual", link = false })
  local snapshot = "one\ntwo\nthree"
  local session = view.open(snapshot, { block_id = "palette-test" }, {})
  vim.fn.feedkeys("gg0" .. vim.keycode("<CR><C-y>") .. "j" .. vim.keycode("<CR><C-n>")
    .. "j" .. vim.keycode("<CR>") .. "Yes, explain why" .. vim.keycode("<CR>"), "xt")
  local function groups()
    local spans, labels = {}, {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(session.source, session.namespace, 0, -1, { details = true })) do
      if mark[4].hl_group then spans[#spans + 1] = mark[4].hl_group end
      if mark[4].virt_text then labels[#labels + 1] = mark[4].virt_text[1][2] end
    end
    eq(spans, labels)
    return spans
  end
  eq({ "RexAnnotationYes", "RexAnnotationNo", "RexAnnotationComment" }, groups())
  local original = vim.o.background
  for _, theme in ipairs({ "dark", "light" }) do
    vim.o.background = theme
    vim.api.nvim_exec_autocmds("OptionSet", { pattern = "background" })
    local colors = {}
    for _, name in ipairs(groups()) do
      local style = vim.api.nvim_get_hl(0, { name = name })
      assert(style.fg and style.bg and style.ctermfg and style.ctermbg)
      assert(not colors[style.bg], "each note type has its own color")
      colors[style.bg] = true
    end
  end
  vim.o.background = original
  vim.api.nvim_exec_autocmds("OptionSet", { pattern = "background" })
  vim.fn.feedkeys("gg0" .. vim.keycode("<C-e>") .. vim.keycode("<C-n>"), "xt")
  eq({ "RexAnnotationNo", "RexAnnotationNo", "RexAnnotationComment" }, groups())
  eq(visual, vim.api.nvim_get_hl(0, { name = "Visual", link = false }))
  eq(snapshot, table.concat(vim.api.nvim_buf_get_lines(session.source, 0, -1, false), "\n"))
  session:close(true)
end)

test("detail keeps native forward and backward search on the backslash shortcuts", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("start\nhit\nhit\nhit", { block_id = "b" }, {})
  vim.fn.feedkeys("gg0/hit" .. vim.keycode("<CR>"), "xt")
  eq({ 2, 0 }, vim.api.nvim_win_get_cursor(0))
  vim.fn.feedkeys("2\\n", "xt")
  eq({ 4, 0 }, vim.api.nvim_win_get_cursor(0))
  vim.fn.feedkeys("\\N", "xt")
  eq({ 3, 0 }, vim.api.nvim_win_get_cursor(0))
  session:close(true)
end)

test("detail help remains complete through resize without changing snapshot bytes", function()
  local view = dofile(root .. "annotate_view.lua")
  local snapshot = "first line\nsecond é line\nthird"
  local session = view.open(snapshot, { block_id = "b" }, {}, string.rep("detail%猫", 12))
  local width, height = vim.o.columns, vim.o.lines
  local header_win
  for _, candidate in ipairs(vim.api.nvim_list_wins()) do
    if candidate ~= vim.api.nvim_get_current_win() then header_win = candidate end
  end
  assert(header_win)
  for _, size in ipairs({ { 40, 20 }, { 60, 24 }, { 120, 35 }, { 40, 20 } }) do
    vim.o.columns, vim.o.lines = size[1], size[2]
    vim.api.nvim_exec_autocmds("VimResized", {})
    vim.cmd("redraw")
    local header_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(header_win), 0, -1, false)
    local rendered = table.concat(header_lines, "\n")
    assert(#header_lines <= vim.api.nvim_win_get_height(header_win), "header rows are vertically clipped")
    for _, line in ipairs(header_lines) do
      assert(vim.api.nvim_strwidth(line) <= vim.api.nvim_win_get_width(header_win), "header line is horizontally clipped")
    end
    for _, help in ipairs({ "v/V select", "Enter note", "n/N notes", "\\n/\\N search", "Ctrl+E edit", "m manage", "p preview", "y copy", "Shift+Enter insert", "Ctrl+Enter send", "Ctrl+W wrap", "q close" }) do
      assert(rendered:find(help, 1, true), "missing header action " .. help)
    end
    assert(vim.api.nvim_win_get_height(header_win) >= 2)
    assert(vim.api.nvim_win_get_height(header_win) < size[2])
  end
  eq(snapshot, table.concat(vim.api.nvim_buf_get_lines(session.source, 0, -1, false), "\n"))
  local header_buf = vim.api.nvim_win_get_buf(header_win)
  session:close(true)
  eq(false, vim.api.nvim_buf_is_valid(header_buf))
  vim.o.columns, vim.o.lines = width, height
end)

test("normal Enter opens the current logical line as a newline-inclusive default", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("first\ncurrent line\nlast", { block_id = "block%source" }, {}, "Codex% REPLY")
  local header_win
  for _, candidate in ipairs(vim.api.nvim_list_wins()) do
    if candidate ~= vim.api.nvim_get_current_win() then header_win = candidate end
  end
  assert(header_win and vim.api.nvim_win_is_valid(header_win))
  local header_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(header_win), 0, -1, false)
  eq("Codex% REPLY", header_lines[1])
  local help = table.concat(header_lines, "\n")
  for _, action in ipairs({ "v/V select", "Enter note", "n/N notes", "\\n/\\N search", "Ctrl+E edit", "m manage", "p preview", "y copy", "Shift+Enter insert", "Ctrl+Enter send", "q close" }) do
    assert(help:find(action, 1, true), action)
  end
  assert(vim.wo[0].statusline:find("block%%source", 1, true))
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.fn.feedkeys(vim.keycode("<CR>") .. "explain" .. vim.keycode("<CR>"), "xt")
  eq("current line\n", session.draft.notes[1].quote)
  eq({ 2, 0, 3, 0 }, vim.list_slice(session.draft.notes[1].range, 1, 4))
  session:close(true)
end)

test("normal Ctrl+Y and Ctrl+N save current-line notes without opening the editor or delivering", function()
  local view = dofile(root .. "annotate_view.lua")
  local deliveries = 0
  local function deliver() deliveries = deliveries + 1 end
  local session = view.open("café\nlast", { block_id = "b" }, { copy = deliver, insert = deliver, send = deliver })
  vim.fn.feedkeys(vim.keycode("<C-y>"), "xt")
  eq(session.source, vim.api.nvim_get_current_buf())
  eq("café\n", session.draft.notes[1].quote)
  eq("Yes", session.draft.notes[1].comment)
  eq({ 1, 0, 2, 0, mode = "V" }, session.draft.notes[1].range)
  vim.api.nvim_win_set_cursor(0, { 2, 2 })
  vim.fn.feedkeys(vim.keycode("<C-n>"), "xt")
  eq(session.source, vim.api.nvim_get_current_buf())
  eq("last", session.draft.notes[2].quote)
  eq("No", session.draft.notes[2].comment)
  eq({ 2, 0, 2, 4, mode = "V" }, session.draft.notes[2].range)
  eq(0, deliveries)
  session:close(true)
end)

test("x confirms removal of the newest note on the current logical line", function()
  local view = dofile(root .. "annotate_view.lua")
  local quits = 0
  local session = view.open("alpha\nbeta\ngamma", { block_id = "b" }, { quit = function() quits = quits + 1 end })
  session.draft:add("alpha\nbeta\n", "older", { 1, 0, 3, 0, mode = "V" })
  session.draft:add("be", "newest", { 2, 0, 2, 2, mode = "v" })
  vim.api.nvim_win_set_cursor(0, { 2, 3 })
  for _, key in ipairs({ "q", vim.keycode("<Esc>") }) do
    vim.fn.feedkeys("x" .. key, "xt")
    eq(2, #session.draft.notes)
    eq(0, quits)
  end
  vim.fn.feedkeys("xx", "xt")
  eq(1, #session.draft.notes)
  eq("older", session.draft.notes[1].comment)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.fn.feedkeys("x", "xt")
  eq(1, #session.draft.notes) -- Exclusive linewise endpoint does not count.
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.fn.feedkeys("xx", "xt")
  eq(0, #session.draft.notes)
  eq(0, quits)
  session:close(true)
end)

test("bookmark panel lists shared text and opens it without an agent transcript", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local quits = 0
  local store = {
    list = function() return { { id = "11111111-1111-4111-8111-111111111111",
      title = "Review checklist", body = "Check errors.\nKeep scope small.",
      created_at = "2026-01-01T00:00:00.000Z", updated_at = "2026-01-01T00:00:00.000Z", revision = 1 } } end,
    create = function() error("create was not requested") end,
    update = function() error("update was not requested") end,
    delete = function() error("delete was not requested") end,
  }
  local copied
  local panel = view.open({ clipboard = true }, store, {
    quit = function() quits = quits + 1 end, copy = function(value) copied = value end,
  })
  local rows = vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false)
  assert(table.concat(rows, "\n"):find("Review checklist", 1, true))
  eq("Bookmark", vim.wo[0].winbar)
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  assert(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("Keep scope small.", 1, true))
  vim.fn.feedkeys("y", "xt")
  eq("Check errors.\nKeep scope small.", copied)
  vim.fn.feedkeys(vim.keycode("<Esc>"), "xt")
  eq(panel.buffer, vim.api.nvim_get_current_buf())
  vim.fn.feedkeys("q", "xt")
  eq(1, quits)
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("bookmark panel creates a reusable snippet and returns to the shared list", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local records, prompts, quits = {}, {}, 0
  local store = {
    list = function() return vim.deepcopy(records) end,
    create = function(title, body)
      local bookmark = { id = "22222222-2222-4222-8222-222222222222", title = title, body = body }
      records[#records + 1] = bookmark
      return vim.deepcopy(records)
    end,
    update = function() error("update was not requested") end,
    delete = function() error("delete was not requested") end,
  }
  local panel = view.open({ clipboard = false }, store, { quit = function() quits = quits + 1 end })
  local original_input = vim.fn.input
  vim.fn.input = function(prompt) prompts[#prompts + 1] = prompt; return "Review steps" end
  vim.fn.feedkeys("a", "xt")
  vim.cmd.stopinsert()
  vim.fn.input = original_input
  eq({ "Bookmark title: " }, prompts)
  local editor = vim.api.nvim_get_current_buf()
  assert(editor ~= panel.buffer)
  vim.api.nvim_buf_set_lines(editor, 0, -1, false, { "Check errors.", "Preserve scope." })
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  eq({ { id = "22222222-2222-4222-8222-222222222222", title = "Review steps",
    body = "Check errors.\nPreserve scope." } }, records)
  eq(panel.buffer, vim.api.nvim_get_current_buf())
  assert(table.concat(vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false), "\n"):find("Review steps", 1, true))
  vim.fn.feedkeys("q", "xt")
  eq(1, quits)
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("bookmark panel edits the selected title and multiline text", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local records = { { id = "33333333-3333-4333-8333-333333333333", title = "Old title", body = "Old body",
    updated_at = "2026-01-01T00:00:00.000Z", revision = 1 } }
  local store = {
    list = function() return vim.deepcopy(records) end,
    create = function() error("create was not requested") end,
    update = function(id, title, body, expected_revision)
      eq(records[1].id, id)
      eq(records[1].revision, expected_revision)
      records[1].title, records[1].body = title, body
      records[1].updated_at = "2026-01-02T00:00:00.000Z"
      records[1].revision = records[1].revision + 1
    end,
    delete = function() error("delete was not requested") end,
  }
  local panel = view.open({ clipboard = false }, store, { quit = function() end })
  local original_input = vim.fn.input
  vim.fn.input = function(prompt, default)
    eq("Bookmark title: ", prompt)
    eq("Old title", default)
    return "Updated title"
  end
  vim.fn.feedkeys("e", "xt")
  vim.cmd.stopinsert()
  vim.fn.input = original_input
  local editor = vim.api.nvim_get_current_buf()
  assert(editor ~= panel.buffer)
  vim.api.nvim_buf_set_lines(editor, 0, -1, false, { "First line", "Second line" })
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  eq("Updated title", records[1].title)
  eq("First line\nSecond line", records[1].body)
  assert(table.concat(vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false), "\n"):find("Updated title", 1, true))
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("bookmark title prompt rejects titles the store would refuse on save", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local records, defaults, notices = {}, {}, {}
  local store = {
    list = function() return vim.deepcopy(records) end,
    create = function(title, body)
      records[#records + 1] = { id = "55555555-5555-4555-8555-555555555555", title = title, body = body }
      return vim.deepcopy(records)
    end,
    update = function() error("update was not requested") end,
    delete = function() error("delete was not requested") end,
  }
  local panel = view.open({ clipboard = false }, store, { quit = function() end })
  local answers = {
    "   ", "\194\160", string.rep(" ", 50000), "", "bad\ttitle",
    "\194\160Padded title\194\160",
  }
  local original_input, original_notify = vim.fn.input, vim.notify
  vim.fn.input = function(prompt, default)
    eq("Bookmark title: ", prompt)
    defaults[#defaults + 1] = #default > 100 and #default or default
    return table.remove(answers, 1)
  end
  vim.notify = function(message) notices[#notices + 1] = message end
  vim.fn.feedkeys("a", "xt")
  eq(panel.buffer, vim.api.nvim_get_current_buf()) -- Blank title re-prompts; empty answer cancels.
  eq(0, #records)
  vim.fn.feedkeys("a", "xt")
  vim.cmd.stopinsert()
  vim.fn.input, vim.notify = original_input, original_notify
  eq({ "", "   ", "\194\160", 50000, "", "bad\ttitle" }, defaults)
  eq({ "title must not be blank", "title must not be blank", "title must not be blank",
    "title must be one line" }, notices)
  local editor = vim.api.nvim_get_current_buf()
  assert(editor ~= panel.buffer)
  vim.api.nvim_buf_set_lines(editor, 0, -1, false, { "Reusable body" })
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  eq("Padded title", records[1].title)
  eq("Reusable body", records[1].body)
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("bookmark removal requires x confirmation and returns to the empty-state list", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local records = { { id = "44444444-4444-4444-8444-444444444444", title = "Temporary", body = "Forget me",
    updated_at = "2026-01-01T00:00:00.000Z", revision = 1 } }
  local store = {
    list = function() return vim.deepcopy(records) end,
    create = function() error("create was not requested") end,
    update = function() error("update was not requested") end,
    delete = function(id, expected_revision)
      eq(records[1].id, id)
      eq(records[1].revision, expected_revision)
      records = {}
    end,
  }
  local panel = view.open({ clipboard = false }, store, { quit = function() end })
  local original_getchar = vim.fn.getcharstr
  vim.fn.getcharstr = function() return "q" end
  vim.fn.feedkeys("x", "xt")
  eq(1, #records)
  vim.fn.getcharstr = function() return "x" end
  vim.fn.feedkeys("x", "xt")
  vim.fn.getcharstr = original_getchar
  eq(0, #records)
  assert(table.concat(vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false), "\n"):find("No bookmarks yet", 1, true))
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("bookmark tab 2 lists your typed messages and saves an edited one as a bookmark", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local records, loads = {}, 0
  local store = {
    list = function() return vim.deepcopy(records) end,
    create = function(title, body)
      records[#records + 1] = { id = "66666666-6666-4666-8666-666666666666", title = title, body = body,
        updated_at = "2026-01-03T00:00:00.000Z", revision = 1 }
      return vim.deepcopy(records)
    end,
    update = function() error("update was not requested") end,
    delete = function() error("delete was not requested") end,
  }
  local panel = view.open({ clipboard = false }, store, {
    quit = function() end,
    messages = function()
      loads = loads + 1
      return { agent = "Claude Code", folder = "~/work/app", truncated = true, messages = {
        { id = "m0", timestamp = "", text = "No known time" },
        { id = "m1", timestamp = "2026-01-01T00:00:00Z", text = "Old question" },
        { id = "m2", timestamp = "2026-01-02T00:00:00Z", text = "Please\treview the plan\nand keep it short" },
      } }
    end,
  })
  eq(0, loads) -- Opening bookmarks never reads the agent.
  vim.fn.feedkeys("2", "xt")
  eq(1, loads)
  local rows = vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false)
  assert(rows[3]:find("Please review the plan", 1, true), rows[3]) -- Newest first.
  assert(rows[4]:find("Old question", 1, true), rows[4])
  eq("  Time │ Message", rows[2])
  eq("       │ No known time", rows[5]) -- An unknown time is left out, not shown as "?".
  assert(vim.wo[0].winbar:find("Messages", 1, true), vim.wo[0].winbar)
  assert(vim.wo[0].winbar:find("~/work/app", 1, true), vim.wo[0].winbar)
  assert(vim.wo[0].statusline:find("older messages not shown", 1, true), vim.wo[0].statusline)
  eq({ 3, 0 }, vim.api.nvim_win_get_cursor(0))

  local original_input = vim.fn.input
  vim.fn.input = function(prompt, default)
    eq("Bookmark title: ", prompt)
    eq("Please review the plan", default)
    return "Review plan"
  end
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  vim.cmd.stopinsert()
  vim.fn.input = original_input
  local editor = vim.api.nvim_get_current_buf()
  assert(editor ~= panel.buffer)
  eq({ "Please\treview the plan", "and keep it short" }, vim.api.nvim_buf_get_lines(editor, 0, -1, false))
  vim.api.nvim_buf_set_lines(editor, 2, 2, false, { "Thanks" })
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  eq({ { id = "66666666-6666-4666-8666-666666666666", title = "Review plan",
    body = "Please\treview the plan\nand keep it short\nThanks", updated_at = "2026-01-03T00:00:00.000Z", revision = 1 } }, records)
  eq(panel.buffer, vim.api.nvim_get_current_buf()) -- Back on your messages, ready for another.
  assert(vim.wo[0].winbar:find("Messages", 1, true), vim.wo[0].winbar)

  vim.fn.feedkeys("1", "xt")
  assert(table.concat(vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false), "\n"):find("Review plan", 1, true))
  eq("Bookmark", vim.wo[0].winbar)
  vim.fn.feedkeys("2", "xt")
  eq(2, loads) -- Each visit reads again, so new messages appear.
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("the reply list keeps its hints and column names in view after a reply", function()
  local view = dofile(root .. "annotate_view.lua")
  for _, count in ipairs({ 3, 25 }) do -- A short list scrolled when the detail help closed.
    local replies = {}
    for index = 1, count do replies[index] = { text = "reply " .. index } end
    local picker = view.pick_replies(replies, { block_id = "b" }, {}, "Codex", nil, nil, { show_preview = false })
    local last = count + 2
    for _, row in ipairs({ 3, last }) do
      vim.api.nvim_win_set_cursor(0, { row, 0 })
      picker.select(row):close(false, true)
      vim.cmd.redraw()
      eq({ row, 0 }, vim.api.nvim_win_get_cursor(0))
      if row == 3 or count == 3 then eq(1, vim.fn.line("w0")) end
      assert(vim.fn.line("w$") >= row)
    end
    vim.cmd("only")
    vim.api.nvim_buf_delete(picker.picker, { force = true })
  end
end)

test("keyboard hints wrap at every width without moving list rows", function()
  local bookmarks = dofile(root .. "bookmarks_view.lua")
  local view = dofile(root .. "annotate_view.lua")
  local function check(buffer, hints)
    local ns = vim.api.nvim_get_namespaces()["rex-annotate-hints"]
    local used = {}
    for _, width in ipairs({ 70, 30, 12 }) do
      vim.api.nvim_win_set_width(0, width)
      vim.api.nvim_exec_autocmds("WinResized", {})
      local lines = { vim.api.nvim_buf_get_lines(buffer, 0, 1, false)[1] }
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buffer, ns, 0, -1, { details = true })) do
        eq(0, mark[2])
        for _, chunks in ipairs(mark[4].virt_lines or {}) do
          lines[#lines + 1] = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, chunks))
        end
      end
      for _, line in ipairs(lines) do assert(vim.fn.strdisplaywidth(line) <= width, line) end
      local text = table.concat(lines)
      for _, hint in ipairs(hints) do assert(text:find(hint, 1, true), hint .. " missing in " .. text) end
      assert(vim.api.nvim_buf_get_lines(buffer, 1, 2, false)[1]:find("│", 1, true)) -- Column names stay on row 2.
      used[#used + 1] = #lines
    end
    assert(used[1] < used[2] and used[2] < used[3], vim.inspect(used))
  end
  vim.cmd("vsplit")
  local other = vim.fn.win_getid(vim.fn.winnr("#"))
  local panel = bookmarks.open({ clipboard = false }, { list = function()
    return { { id = "b1", title = "One", body = "text", revision = 1 } }
  end }, { quit = function() end, messages = function()
    return { agent = "Codex", messages = { { id = "m1", timestamp = "", text = "Hello" } } }
  end })
  check(panel.buffer, { "Enter view", "Ctrl+Enter send", "xx remove", "2 messages", "q/Esc close" })
  vim.fn.feedkeys("2", "xt")
  check(panel.buffer, { "Enter save as bookmark", "1 bookmark", "q/Esc close" })
  vim.api.nvim_win_set_buf(0, vim.api.nvim_create_buf(false, true)) -- Keep the split open.
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
  local picker = view.pick_replies({ { text = "reply" } }, { block_id = "b" }, {}, "Codex", nil, nil,
    { show_preview = false })
  check(picker.picker, { "Enter open", "m manage", "Ctrl+Enter send", "Ctrl+D/U scroll", "q/Esc close" })
  vim.api.nvim_win_close(other, true)
  vim.api.nvim_buf_delete(picker.picker, { force = true })
end)

test("bookmark table aligns wide titles, marks cut cells, and refits on resize", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local loads = 0
  local store = { list = function()
    loads = loads + 1
    return {
      { id = "b1", title = string.rep("猫", 30), body = string.rep("long body ", 40), revision = 1,
        updated_at = os.date("!%Y-%m-%dT%H:%M:%S.000Z", os.time() - 7200) },
      { id = "b2", title = "A │ B", body = "short", revision = 1 },
    }
  end }
  vim.cmd("vsplit") -- Set the window width itself: 0.12 ignores 'columns' without a UI.
  local other = vim.fn.win_getid(vim.fn.winnr("#"))
  vim.api.nvim_win_set_width(0, 40)
  local panel = view.open({ clipboard = false }, store, { quit = function() end })
  local function check(title_width)
    local rows = vim.api.nvim_buf_get_lines(panel.buffer, 1, -1, false)
    local padding = string.rep(" ", title_width - 5)
    eq("Edited │ Title" .. padding .. " │ Text", rows[1])
    assert(rows[2]:find("    2h │ 猫", 1, true) == 1 and rows[2]:find("猫…", 1, true), rows[2])
    eq("       │ A | B" .. padding .. " │ short", rows[3])
    eq(title_width + 12, vim.fn.strdisplaywidth(rows[2]:sub(1, rows[2]:find("long", 1, true) - 1)))
  end
  check(14)
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  vim.api.nvim_win_set_width(0, 60)
  vim.api.nvim_exec_autocmds("WinResized", {})
  check(21)
  eq({ 4, 0 }, vim.api.nvim_win_get_cursor(0))
  eq(1, loads) -- A resize does not read the store again.
  vim.cmd.redraw()
  local position = vim.fn.screenpos(0, 3, 1)
  eq("…", vim.fn.screenstring(position.row, position.col + 59)) -- The last column shows its cut.
  vim.api.nvim_win_close(other, true)
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("bookmark tab 2 explains when no agent or message list is available", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local store = { list = function() return {} end }
  local panel = view.open({ clipboard = false }, store, { quit = function() end })
  vim.fn.feedkeys("2", "xt")
  assert(table.concat(vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false), "\n"):find("No coding agent", 1, true))
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt") -- A notice row is not a message.
  eq(panel.buffer, vim.api.nvim_get_current_buf())
  vim.api.nvim_buf_delete(panel.buffer, { force = true })

  local attempts = 0
  panel = view.open({ clipboard = false }, store, { quit = function() end, messages = function()
    attempts = attempts + 1
    error("This Pi needs the updated rex-annotation bridge.\nstack detail", 0)
  end })
  vim.fn.feedkeys("2", "xt")
  local text = table.concat(vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false), "\n")
  assert(text:find("updated rex-annotation bridge", 1, true), text)
  assert(not text:find("stack detail", 1, true), text)
  vim.fn.feedkeys("2", "xt")
  eq(2, attempts) -- A failed read is retried, not cached.
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("bookmark tabs refresh their header and lists instead of showing old data", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local records = { { id = "b1", title = "First", body = "one", revision = 1 },
    { id = "b2", title = "Second", body = "two", revision = 1 } }
  local folder, messages, during = "~/old", { { id = "m1", timestamp = "", text = "Old message" } }, nil
  local focus, loads = nil, 0
  local panel = view.open({ clipboard = false }, { list = function() return vim.deepcopy(records) end }, {
    quit = function() end,
    messages = function()
      loads = loads + 1
      if loads < 10 then focus() end -- A focus event during a read must not start another.
      during = { vim.wo[0].winbar, vim.wo[0].statusline }
      return { agent = "Codex", folder = folder, messages = vim.deepcopy(messages) }
    end,
  })
  focus = function() vim.api.nvim_exec_autocmds("FocusGained", { buffer = panel.buffer }) end
  local function row() return vim.api.nvim_get_current_line() end
  local function text() return table.concat(vim.api.nvim_buf_get_lines(panel.buffer, 0, -1, false), "\n") end

  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  table.insert(records, 1, { id = "b3", title = "From another pane", body = "three", revision = 1 })
  focus()
  assert(text():find("From another pane", 1, true), text())
  assert(row():find("Second", 1, true), row()) -- The selected bookmark stays selected.
  eq(nil, during) -- Focus alone never reads the agent from tab 1.

  vim.fn.feedkeys("2", "xt")
  assert(during[1]:find("^Messages") and during[1]:find("reading", 1, true), during[1])
  assert(not during[2]:find("3 items", 1, true), during[2])
  folder = "~/new"
  messages[2] = { id = "m2", timestamp = "", text = "New message" }
  focus()
  assert(text():find("New message", 1, true), text())
  assert(row():find("Old message", 1, true), row())
  assert(vim.wo[0].winbar:find("~/new", 1, true), vim.wo[0].winbar)
  assert(vim.wo[0].statusline:find("2 messages", 1, true), vim.wo[0].statusline)
  messages[3] = { id = "m3", timestamp = "", text = "Newest message" }
  vim.fn.feedkeys("2", "xt")
  assert(text():find("Newest message", 1, true), text())
  eq(3, loads)
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("Ctrl+Enter sends the selected bookmark from the list or its detail, and keeps the panel on failure", function()
  local view = dofile(root .. "bookmarks_view.lua")
  local sent, quits, failure, notices = {}, 0, nil, {}
  local panel = view.open({ clipboard = false }, { list = function()
    return { { id = "b1", title = "First", body = "one", revision = 1 },
      { id = "b2", title = "Second", body = "two\nlines", revision = 1 } }
  end }, {
    quit = function() quits = quits + 1 end,
    send = function(payload)
      if failure then error(failure, 0) end
      sent[#sent + 1] = payload
    end,
    messages = function() return { messages = { { id = "m", timestamp = "", text = "Typed" } } } end,
  })
  local send = vim.keycode("<C-CR>")
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  failure = "Destination process changed; copy 100% instead\ntrace"
  vim.fn.feedkeys(send, "xt")
  eq(0, quits)
  eq(panel.buffer, vim.api.nvim_get_current_buf())
  assert(vim.wo[0].statusline:find("copy 100%% instead", 1, true), vim.wo[0].statusline)
  assert(not vim.wo[0].statusline:find("trace", 1, true), vim.wo[0].statusline)
  failure = nil
  vim.fn.feedkeys(send, "xt")
  eq({ "two\nlines" }, sent)
  eq(1, quits)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.fn.feedkeys(vim.keycode("<CR>"), "xt")
  vim.fn.feedkeys(send, "xt")
  eq({ "two\nlines", "one" }, sent)
  eq(2, quits)
  vim.fn.feedkeys("q", "xt")

  vim.fn.feedkeys("2", "xt")
  local original_notify = vim.notify
  vim.notify = function(message) notices[#notices + 1] = message end
  vim.fn.feedkeys(send, "xt") -- A listed message is not a bookmark, and it may be cut.
  vim.notify = original_notify
  eq(2, #sent)
  assert(notices[1]:find("save this message as a bookmark", 1, true), vim.inspect(notices))
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("several selected bookmarks are sent as one message or removed together", function()
  vim.cmd("only")
  local view = dofile(root .. "bookmarks_view.lua")
  local records = {}
  for index, title in ipairs({ "First", "Second", "Third", "Fourth" }) do
    records[index] = { id = "b" .. index, title = title, body = "text " .. index, revision = index }
  end
  local sent, removed, quits, failure, notices = {}, {}, 0, nil, {}
  local panel = view.open({ clipboard = false }, {
    list = function() return vim.deepcopy(records) end,
    delete = function(id) removed[#removed + 1] = { id } end,
    delete_many = function(chosen)
      if failure then error(failure, 0) end
      removed[#removed + 1] = vim.tbl_map(function(item) return { item.id, item.revision } end, chosen)
      records = vim.tbl_filter(function(record)
        return not vim.iter(chosen):any(function(item) return item.id == record.id end)
      end, records)
    end,
  }, {
    quit = function() quits = quits + 1 end,
    send = function(payload)
      if failure then error(failure, 0) end
      sent[#sent + 1] = payload
    end,
    messages = function() return { messages = { { id = "m", timestamp = "", text = "Typed" } } } end,
  })
  local function press(keys) vim.fn.feedkeys(vim.keycode(keys), "xt") end
  local function selected()
    local result = {}
    local namespace = vim.api.nvim_get_namespaces()["rex-bookmarks-selected"]
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(panel.buffer, namespace, 0, -1, {})) do
      result[#result + 1] = mark[2] + 1
    end
    return result
  end
  local function row() return vim.api.nvim_win_get_cursor(0)[1] end

  -- Space selects and moves down; the order of the list decides, not the order of the keys.
  vim.api.nvim_win_set_cursor(0, { 5, 0 })
  press("<Space>")
  eq(6, row())
  press("gg3G<Space>")
  eq({ 3, 5 }, selected())
  assert(vim.wo[0].statusline:find("4 items · 2 selected", 1, true), vim.wo[0].statusline)
  failure = "Destination process changed"
  press("<C-CR>")
  eq({ 0, { 3, 5 } }, { quits, selected() }) -- A failed send keeps the selection.
  failure = nil
  press("<C-CR>")
  eq({ "text 1\n\ntext 3" }, sent)
  eq(1, quits)

  -- A refresh and the other tab keep the selection; a bookmark that is gone leaves it.
  press("2")
  eq({}, selected())
  local original_notify = vim.notify
  vim.notify = function(message) notices[#notices + 1] = message end
  press("3G<Space>")
  vim.notify = original_notify
  assert(notices[1]:find("Press 1", 1, true), vim.inspect(notices))
  table.remove(records, 1)
  press("1")
  eq({ 4 }, selected())
  press("4G<Space>")
  eq({}, selected())

  -- In visual mode Space takes the range, and again gives it up.
  press("3GVj<Space>")
  eq({ 3, 4 }, selected())
  eq("n", vim.api.nvim_get_mode().mode)
  press("3GVj<Space>")
  eq({}, selected())
  press("GVk<Space>")
  eq({ 4, 5 }, selected())
  press("<Esc>") -- First clears the selection, then closes.
  eq({ {}, 1 }, { selected(), quits })
  press("<Esc>")
  eq(2, quits)

  local original_getchar = vim.fn.getcharstr
  local answer = "q"
  vim.fn.getcharstr = function() return answer end
  press("3GVjx")
  eq({ {}, { 3, 4 } }, { removed, selected() }) -- Cancelled: nothing is removed.
  answer = "x"
  press("x")
  vim.fn.getcharstr = original_getchar
  eq({ { { "b2", 2 }, { "b3", 3 } } }, removed)
  eq({}, selected())
  assert(vim.api.nvim_buf_get_lines(panel.buffer, 2, -1, false)[1]:find("Fourth", 1, true))
  press("3GV<C-CR>")
  eq({ "text 1\n\ntext 3", "text 4" }, sent) -- One bookmark is sent unchanged.
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("Ctrl+U and Ctrl+D move bookmarks, and the cursor and the selection follow them", function()
  vim.cmd("only")
  local view = dofile(root .. "bookmarks_view.lua")
  local records, moves = {}, {}
  for index, title in ipairs({ "First", "Second", "Third" }) do
    records[index] = { id = "b" .. index, title = title, body = "text " .. index, revision = 1 }
  end
  local panel = view.open({ clipboard = false }, {
    list = function() return vim.deepcopy(records) end,
    move = function(ids, direction)
      moves[#moves + 1] = { ids, direction }
      if direction == "down" then table.insert(records, 2, table.remove(records, 1)) end
    end,
  }, { quit = function() end,
    messages = function() return { messages = { { id = "m", timestamp = "", text = "Typed" } } } end })
  local function press(keys) vim.fn.feedkeys(vim.keycode(keys), "xt") end
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  press("<C-d>")
  eq({ { { "b1" }, "down" } }, moves)
  eq(4, vim.api.nvim_win_get_cursor(0)[1])
  assert(vim.api.nvim_get_current_line():find("First", 1, true))
  press("3GVj<C-u>") -- A range, and then the selection it leaves.
  press("5G<C-u>")
  eq({ { "b2", "b1" }, "up" }, moves[2])
  eq({ { "b2", "b1" }, "up" }, moves[3])
  eq(5, vim.api.nvim_win_get_cursor(0)[1]) -- Not moved: another bookmark is under the cursor.
  assert(vim.wo[0].statusline:find("2 selected", 1, true), vim.wo[0].statusline)
  press("2<C-d>")
  eq(3, #moves) -- Messages stay in time order.
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
end)

test("a slow bookmark list that fails leaves no loading text and no hidden rows", function()
  vim.cmd("only")
  local fails, deleted, sent = false, 0, 0
  local record = { id = "b1", title = "First", body = "text", revision = 1 }
  local panel = dofile(root .. "bookmarks_view.lua").open({ clipboard = false }, {
    list = function(on_wait)
      if fails then on_wait(); error("Bookmark storage timed out", 0) end
      return { record }
    end,
    delete = function() deleted = deleted + 1 end,
  }, { quit = function() end, send = function() sent = sent + 1 end,
    messages = function() return { messages = { { id = "m", timestamp = "", text = "Typed" } } } end })
  local function press(keys) vim.fn.feedkeys(vim.keycode(keys), "xt") end
  local old_notify, messages = vim.notify, {}
  vim.notify = function(message) messages[#messages + 1] = message end
  local ok, err = pcall(function()
    press("<CR>")
    fails = true
    press("q")
    assert(table.concat(messages, "\n"):find("timed out", 1, true), vim.inspect(messages))
    eq({ "", "Could not read the bookmarks. Press 1 to try again." }, vim.api.nvim_buf_get_lines(0, 1, -1, false))
    assert(not vim.wo[0].statusline:find("reading", 1, true))
    press("xx")
    eq(0, deleted)
    press("2")
    assert(vim.api.nvim_get_current_line():find("Typed", 1, true))
    press("1") -- It fails over your messages too.
    eq("Could not read the bookmarks. Press 1 to try again.", vim.api.nvim_get_current_line())
    press("<C-CR>")
    eq(0, sent)
    fails = false
    press("1")
    assert(vim.api.nvim_get_current_line():find("First", 1, true))
  end)
  vim.notify = old_notify
  vim.api.nvim_buf_delete(panel.buffer, { force = true })
  assert(ok, err)
end)

test("a list or reply that is still being read already has the header it keeps", function()
  local old_system, old_state = vim.system, vim.env.XDG_STATE_HOME
  vim.env.XDG_STATE_HOME = vim.fn.tempname()
  local view = dofile(root .. "annotate_view.lua")
  local function screen()
    local result = {}
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local info = vim.fn.getwininfo(win)[1]
      result[#result + 1] = { row = info.winrow, height = info.height, winbar = vim.wo[win].winbar,
        lines = vim.api.nvim_buf_get_lines(info.bufnr, 0, -1, false) }
    end
    return result
  end
  local waiting, answer
  vim.system = function(command)
    return { wait = function()
      if command[1] == "python3" then waiting = screen() end
      return answer
    end }
  end
  local target = { session_id = "s", block_id = "b", summary = false, render_markdown = false,
    process = { foreground = { pid = 42, path = "/bin/codex", cwd = "/work/app" } } }
  local function start(options)
    vim.cmd("only")
    vim.wo[0].list = false -- As in a new pane.
    view.start(vim.tbl_extend("force", vim.deepcopy(target), options))
    return screen()
  end
  local ok, err = pcall(function()
    answer = { code = 0, stdout = vim.json.encode({ sessionId = "s", replies = { { id = "r", text = "The reply" } } }) }
    local shown = start({})
    eq(2, #waiting)
    eq(shown[1], waiting[1]) -- The whole help bar.
    eq({ shown[2].row, shown[2].height }, { waiting[2].row, waiting[2].height })
    local middle = math.ceil(waiting[2].height / 2)
    assert(waiting[2].lines[middle]:find("^%s+Reading the replies…$"), vim.inspect(waiting[2]))
    eq({ "The reply" }, shown[2].lines)

    shown = start({ auto_open_latest = false })
    eq({ shown[1].winbar, shown[1].lines[1], shown[1].lines[2] },
      { waiting[1].winbar, waiting[1].lines[1], waiting[1].lines[2] })

    for _, options in ipairs({ {}, { auto_open_latest = false } }) do
      answer = { code = 1, stderr = "no active reply binding" }
      shown = start(options)
      eq(1, #shown) -- The error screen has the pane for itself.
      eq("", shown[1].winbar)
      assert(table.concat(shown[1].lines, "\n"):find("no active reply binding", 1, true))
      eq(false, vim.wo[0].list)
    end
  end)
  vim.system, vim.env.XDG_STATE_HOME = old_system, old_state
  vim.cmd("only")
  assert(ok, err)
end)

test("your own Lua file runs once the view is drawn, and a mistake in it is reported there", function()
  local old_system, old_state, old_notify = vim.system, vim.env.XDG_STATE_HOME, vim.notify
  vim.env.XDG_STATE_HOME = vim.fn.tempname()
  vim.system = function()
    return { wait = function()
      return { code = 0, stdout = vim.json.encode({ sessionId = "s", replies = { { id = "r", text = "The reply" } } }) }
    end }
  end
  local messages, file = {}, vim.fn.tempname() .. ".lua"
  vim.notify = function(message) messages[#messages + 1] = message end
  vim.fn.writefile({
    "_G.init_saw = vim.api.nvim_buf_get_lines(0, 0, -1, false)",
    'vim.keymap.set("n", "q", "ix")',
    'vim.keymap.set("n", ";", "G")',
  }, file)
  local function start(path)
    vim.cmd("only")
    dofile(root .. "annotate_view.lua").start({ session_id = "s", block_id = "b", summary = false, render_markdown = false,
      process = { foreground = { pid = 42, path = "/bin/codex", cwd = "/work/app" } }, init = path })
  end
  local ok, err = pcall(function()
    start(file)
    eq(nil, _G.init_saw)
    assert(vim.wait(1000, function() return _G.init_saw end))
    eq({ "The reply" }, _G.init_saw)
    eq("G", vim.fn.maparg(";", "n"))
    eq(1, vim.fn.maparg("q", "n", false, true).buffer) -- The view's own keys win.
    eq({}, messages)
    start(file .. ".missing")
    assert(vim.wait(1000, function() return #messages > 0 end))
    assert(messages[1]:find("^init: .*%.missing"), messages[1])
    eq({ "The reply" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  end)
  vim.system, vim.env.XDG_STATE_HOME, vim.notify = old_system, old_state, old_notify
  _G.init_saw = nil
  for _, key in ipairs({ "q", ";" }) do pcall(vim.keymap.del, "n", key) end
  vim.fn.delete(file)
  vim.cmd("only")
  assert(ok, err)
end)

test("sending a bookmark targets the pane's current agent and conversation", function()
  local view = dofile(root .. "annotate_view.lua")
  local target = { session_id = "session:test", block_id = "block:source" }
  local old_system = vim.system
  local process, sessions, calls, inputs
  vim.system = function(command, options)
    local value
    local function rex_call(method, args)
      eq("block:source", args.block_id)
      calls[#calls + 1] = method:match("[^.]+$")
      if calls[#calls] == "process" then return process end
      if calls[#calls] == "modes" then return { modes = { { number = 2004, ansi = false, set = true } } } end
      inputs[#inputs + 1] = args.args
      return {}
    end
    if command[1] == "rex" and command[4] == "do" then
      local request = vim.json.decode(options.stdin, { luanil = { object = true, array = true } })
      value = setfenv(assert(loadstring(command[8])), { dofile = dofile, pcall = pcall, error = error,
        tostring = tostring, unpack = unpack, rex = { args = request, call = rex_call } })()
    elseif command[1] == "rex" then
      value = rex_call(command[6], vim.json.decode(options.stdin))
    else
      eq("replies", command[3]) -- Works before a new conversation has a transcript.
      calls[#calls + 1] = "replies"
      value = { sessionId = #sessions > 1 and table.remove(sessions, 1) or sessions[1], replies = {} }
    end
    return { wait = function() return { code = 0, stdout = vim.json.encode(value) } end }
  end
  local ok, err = pcall(function()
    process, sessions = { foreground = { pid = 42, path = "/bin/codex" } }, { "s" }
    calls, inputs = {}, {}
    view.send_bookmark(target, "Check errors.\nKeep scope.")
    eq({ { parts = { { paste = "Check errors.\nKeep scope." }, { key = "enter" } } } }, inputs)

    sessions, calls, inputs = { "s", "other" }, {}, {}
    local sent, message = pcall(view.send_bookmark, target, "text")
    assert(not sent and tostring(message):find("conversation changed", 1, true), message)
    eq({}, inputs)

    process, calls = { foreground = { pid = 43, path = "/bin/zsh" } }, {}
    sent, message = pcall(view.send_bookmark, target, "text")
    assert(not sent and tostring(message):find("No coding agent", 1, true), message)
    eq({ "process" }, calls)
    eq({}, inputs)
  end)
  vim.system = old_system
  assert(ok, err)
end)

test("sending a bookmark to Pi checks its process right before the one send", function()
  local view = dofile(root .. "annotate_view.lua")
  local uv, pid = vim.uv, vim.uv.os_getpid()
  local folder = "/tmp/rex-annotate-pi-" .. uv.getuid()
  uv.fs_mkdir(folder, 448)
  local path = folder .. "/" .. pid .. ".sock"
  local server, events, foreground = uv.new_pipe(false), {}, nil
  assert(server:bind(path))
  uv.fs_chmod(path, 384)
  server:listen(8, function()
    local client = uv.new_pipe(false)
    server:accept(client)
    client:read_start(function(_, chunk)
      if not chunk then return end
      local request = vim.json.decode(chunk)
      events[#events + 1] = request.op == "send" and "send " .. request.sessionId .. " " .. request.text or request.op
      client:write(vim.json.encode({ ok = true, pid = pid, sessionId = "conversation" }), function() client:close() end)
    end)
  end)
  local pi = { pid = pid, path = "/opt/node", argv0 = "pi" }
  local old_system = vim.system
  vim.system = function(command)
    eq("com.superlogical.terminal.process", command[6])
    events[#events + 1] = "process"
    return { wait = function() return { code = 0, stdout = vim.json.encode({ foreground = foreground }) } end }
  end
  local ok, err = pcall(function()
    local target = { session_id = "session:test", block_id = "block:source", process = { foreground = pi } }
    foreground = pi
    view.send_bookmark(target, "Check errors.")
    eq({ "status", "process", "send conversation Check errors." }, events)
    events, foreground = {}, { pid = pid, path = "/bin/zsh" } -- Pi has left the pane but still runs.
    assert(not pcall(view.send_bookmark, target, "text"))
    eq({ "status", "process" }, events)
    events, foreground, target.process = {}, pi, nil -- The open action could not see the process.
    view.send_bookmark(target, "text")
    eq({ "process", "status", "process", "send conversation text" }, events)
  end)
  vim.system = old_system
  server:close()
  uv.fs_unlink(path)
  assert(ok, err)
end)

test("startup passes the pane's folder and last message to the picker, and tab 2 reads the same agent", function()
  local state = vim.fn.tempname()
  local old_data_home, old_system = vim.env.XDG_DATA_HOME, vim.system
  local previous = {}
  for _, item in ipairs(vim.api.nvim_get_autocmds({ event = "VimLeavePre" })) do previous[item.id] = true end
  vim.env.XDG_DATA_HOME = state
  local calls, opening = {}, nil
  vim.system = function(command, options)
    local function reply(value)
      return { wait = function() return { code = 0, stdout = vim.json.encode(value) } end }
    end
    if command[1] == "rex" then
      calls[#calls + 1] = command[6]
      return reply({ foreground = { pid = 4242, path = "/opt/homebrew/bin/codex", cwd = "/work/app" } })
    end
    if command[1] == "python3" and command[2]:find("bookmark_store.py", 1, true) then
      return reply({ bookmarks = {} }) -- A slow real process here would open the error screen instead.
    end
    if command[1] == "python3" and command[2]:find("session_replies.py", 1, true) then
      calls[#calls + 1] = command[3]
      if command[3] == "replies" then
        return { wait = function()
          opening = { vim.wo[0].winbar, vim.api.nvim_buf_get_lines(0, 0, -1, false)[2] }
          return reply({ sessionId = "s", lastMessage = { id = "m", afterReplies = 1 }, replies = {
            { id = "r1", text = "Older reply" }, { id = "r2", text = "Newer reply" } } }):wait()
        end }
      end
      if command[3] == "messages" then
        return reply({ sessionId = "s", truncated = false,
          messages = { { id = "m", timestamp = "2026-01-01T00:00:00Z", text = "Ship it" } } })
      end
    end
    return old_system(command, options)
  end
  local ok, err = pcall(function()
    local view = dofile(root .. "annotate_view.lua")
    view.start({ session_id = "session:test", block_id = "block:source", client_id = "client:local",
      clipboard = true, auto_open_latest = false, summary = false, render_markdown = false })
    eq({ "com.superlogical.terminal.process", "replies" }, calls)
    eq({ vim.wo[0].winbar, "  Time │ Notes │ Reply" }, opening) -- In place while the agent is read.
    assert(vim.wo[0].winbar:find("/work/app", 1, true), vim.wo[0].winbar)
    local marks = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_create_namespace("rex-annotate-picker-last-message"),
      0, -1, { details = true })
    eq(1, #marks)
    eq(3, marks[1][2]) -- Above the older reply, on row 4.
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if win ~= vim.api.nvim_get_current_win() then vim.api.nvim_win_close(win, true) end
    end

    calls = {}
    view.start({ mode = "bookmarks", session_id = "session:test", block_id = "block:source",
      client_id = "client:local", clipboard = true })
    eq({}, calls) -- Bookmarks open without reading the agent.
    vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })

    -- The open action already saw the process, so the view reads the replies at once.
    local process = { foreground = { pid = 4242, path = "/opt/homebrew/bin/codex", cwd = "/work/app" } }
    view.start({ session_id = "session:test", block_id = "block:source", client_id = "client:local",
      clipboard = true, auto_open_latest = false, summary = false, render_markdown = false, process = process })
    eq({ "replies" }, calls)
    assert(vim.wo[0].winbar:find("/work/app", 1, true), vim.wo[0].winbar)
    -- Messages still check the pane first: a guess about another process is thrown away.
    calls = {}
    eq("Ship it", view.load_messages({ session_id = "session:test", block_id = "block:source", process = process }).messages[1].text)
    eq({ "messages", "com.superlogical.terminal.process" }, calls)
    calls, process.foreground.pid = {}, 1
    eq("Ship it", view.load_messages({ session_id = "session:test", block_id = "block:source", process = process }).messages[1].text)
    eq({ "messages", "com.superlogical.terminal.process", "messages" }, calls)

    vim.cmd("only")
    calls = {}
    view.start({ mode = "bookmarks", session_id = "session:test", block_id = "block:source",
      client_id = "client:local", clipboard = true })
    eq({}, calls)
    local opened = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    assert(opened:find("No bookmarks yet", 1, true), opened)
    vim.fn.feedkeys("2", "xt")
    eq({ "com.superlogical.terminal.process", "messages" }, calls)
    assert(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("Ship it", 1, true))
    assert(vim.wo[0].winbar:find("/work/app", 1, true), vim.wo[0].winbar)
  end)
  vim.system, vim.env.XDG_DATA_HOME = old_system, old_data_home
  for _, item in ipairs(vim.api.nvim_get_autocmds({ event = "VimLeavePre" })) do
    if not previous[item.id] then vim.api.nvim_del_autocmd(item.id) end
  end
  vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })
  vim.fn.delete(state, "rf")
  assert(ok, err)
end)

test("iPad overlay option, focusing an open view, and the opt-in debug record", function()
  local actions, calls, queued, created, encoded = {}, {}, {}, nil, nil
  local blocks = {}
  local client = { info = { platform = "ios" }, principal = { transport = "tailscale", kind = "tailscale" } }
  local view = { active_window_id = "window:source", windows = {
    { window_id = "window:source", label = "agent", focused_block_id = "block:source", layers = {
      { layer_id = "layer:tiled", kind = "tiled", blocks = { "block:source" },
        layout = { block_id = "block:source", rect = { 0, 0, 1, 1 } } },
      { layer_id = "layer:open", kind = "floating", blocks = { "block:open-overlay" },
        layout = { block_id = "block:open-overlay" } },
    } },
    { window_id = "window:notes", label = "Annotations", focused_block_id = "block:open-tab", layers = {
      { layer_id = "layer:notes", kind = "tiled", blocks = { "block:open-tab" }, layout = { block_id = "block:open-tab" } },
    } },
  } }
  _G.rex = {
    action = function(definition) actions[definition.name] = definition end,
    bind = function() end,
    client = { queue = function(action, args) queued[#queued + 1] = { action, args } end },
    json = { encode = function(value) encoded = value; return vim.json.encode(value) end },
    exec = function() return { ok = true } end,
    call = function(method, args)
      calls[#calls + 1] = { method, args }
      if method == "session.describe_block" then return { block = { block_id = "block:source", label = "agent pane",
        creator_name = "com.superlogical.terminal", window_id = "window:source", host_id = "host:local" } } end
      if method == "server.status" then return { host_id = "host:local" } end
      if method == "client.inspect" then return { client = client } end
      if method == "session.list_blocks" then return { blocks = blocks } end
      if method == "session.view" then return view end
      if method == "session.new_layer" then created = args; return { layer_id = "layer:new", block_ids = { "block:new" } } end
      if method == "session.new_window" then created = args; return { window_id = "window:new", block_ids = { "block:new" } } end
      if method == "session.disown_block" or method == "session.set_layer_state" or method == "session.focus_block" then return {} end
      error(method)
    end,
  }
  local function called(name)
    return vim.tbl_filter(function(call) return call[1] == name end, calls)
  end
  local context = { session_id = "session:test", block_id = "block:source", client_id = "client:ipad", origin = "palette" }
  local plugin = dofile(root .. "annotate.lua")

  plugin.setup({ ios_placement = "overlay", debug = true, keys = { reply = { send = "s" } } })
  calls = {}
  actions.annotate_open.run(context, {})
  eq("window:source", created.window_id)
  bounds_eq({ 0, 0.05, 1, 0.9 }, created.bounds) -- Full width on iPad.
  eq({ reply = { send = "s" } }, encoded.keys)
  eq(false, encoded.separate_tab)
  eq(false, encoded.clipboard)
  eq({ { "session.set_layer_state", { session_id = "session:test", layer_id = "layer:new", state = "normal", focus = true } } },
    called("session.set_layer_state"))
  eq({ origin = "palette", platform = "ios", client_id = "client:ipad", block_id = "block:source",
    block_label = "agent pane", source_window_id = "window:source", source_tab = "agent",
    active_window_id = "window:source", active_tab = "agent", focused_block_id = "block:source",
    server_block_id = "block:source", pane_from = "server" }, encoded.debug)
  -- The iPad app does not follow the server's focus by itself; it is asked to show the window again.
  eq({ { "session.select", { session_id = "session:test", window_id = "window:source" } } }, queued)

  -- An open overlay on the iPad is raised on the server and shown again by the app.
  blocks = { { block_id = "block:open-overlay", label = "Annotation: block:source", window_id = "window:source" } }
  created, calls, queued = nil, {}, {}
  actions.annotate_open.run(context, {})
  eq(nil, created)
  eq({ { "session.set_layer_state", { session_id = "session:test", layer_id = "layer:open", state = "normal", focus = true } } },
    called("session.set_layer_state"))
  eq({ { "session.select", { session_id = "session:test", window_id = "window:source" } } }, queued)
  blocks = {}

  plugin.setup({ theme = "terminal" })
  created = nil
  actions.annotate_open.run(context, {})
  eq(nil, created.layout.block.options.theme)
  eq("terminal", encoded.theme)
  eq(false, (pcall(plugin.setup, { theme = "blue" })))

  plugin.setup({})
  created, encoded = nil, nil
  actions.annotate_open.run(context, {})
  eq("Annotations", created.window_label) -- The tab stays the default on iPad.
  eq("#161922", created.layout.block.options.theme.background)
  eq(true, encoded.separate_tab)
  eq(nil, encoded.debug)

  -- An open view is focused instead of refused, so its unsent notes stay.
  blocks = { { block_id = "block:open-tab", label = "Annotation: block:source", window_id = "window:notes" } }
  created, calls, queued = nil, {}, {}
  local result = actions.annotate_open.run(context, {})
  eq(nil, created)
  eq({ { "session.focus_block", { session_id = "session:test", block_id = "block:open-tab" } } }, called("session.focus_block"))
  eq({ { "client.tab.goto", { index = 2 } } }, queued)
  eq({ "block:open-tab" }, result.block_ids)

  client = { info = { platform = "macos" }, principal = { transport = "unix" } }
  blocks = { { block_id = "block:open-overlay", label = "Bookmarks: block:source", window_id = "window:source" } }
  created, calls, queued = nil, {}, {}
  actions.bookmarks_open.run(context, {})
  eq(nil, created)
  eq({ { "session.set_layer_state", { session_id = "session:test", layer_id = "layer:open", state = "normal", focus = true } } },
    called("session.set_layer_state"))
  eq({}, called("session.focus_block"))
  eq({}, queued)
end)

test("an iPad action opens on the pane the iPad shows, not the server's focused pane", function()
  -- Recorded on Rex 1.0.1 with the iPad app 1.0.4-preview: switching tabs or tapping a pane on
  -- the iPad never moved the session's focus, but the iPad took ownership of the panes it showed.
  local actions, calls, queued, created, encoded = {}, {}, {}, nil, nil
  local described = {
    ["block:server"] = { label = "rex-annotation", window_id = "window:server", owner = "client:mac" },
    ["block:shown"] = { label = "task management", window_id = "window:shown", owner = "client:ipad" },
    ["block:left"] = { label = "left", window_id = "window:split", owner = "client:ipad" },
    ["block:right"] = { label = "right", window_id = "window:split", owner = "client:ipad" },
    ["block:other"] = { label = "lovina", window_id = "window:other", owner = "client:ipad" },
  }
  local blocks, requested = {}, {}
  local function pane(id)
    local block = vim.deepcopy(described[id])
    block.block_id, block.creator_name, block.host_id, block.placement = id, "com.superlogical.terminal", "host:local", "placed"
    return block
  end
  local view = { active_window_id = "window:server", windows = {
    { window_id = "window:server", label = "rex-annotation", focused_block_id = "block:server", layers = {
      { layer_id = "layer:server", kind = "tiled", blocks = { "block:server" }, layout = { block_id = "block:server", rect = { 0, 0, 1, 1 } } } } },
    { window_id = "window:shown", label = "task management", focused_block_id = "block:shown", layers = {
      { layer_id = "layer:shown", kind = "tiled", blocks = { "block:shown" }, layout = { block_id = "block:shown", rect = { 0, 0, 1, 1 } } } } },
    { window_id = "window:split", label = "split", focused_block_id = "block:right", layers = {
      { layer_id = "layer:split", kind = "tiled", blocks = { "block:left", "block:right" },
        layout = { split = { before = { block_id = "block:left", rect = { 0, 0, 0.5, 1 } },
          after = { block_id = "block:right", rect = { 0.5, 0, 0.5, 1 } } } } } } },
    { window_id = "window:other", label = "lovina", focused_block_id = "block:other", layers = {
      { layer_id = "layer:other", kind = "tiled", blocks = { "block:other" },
        layout = { block_id = "block:other", rect = { 0, 0, 1, 1 } } } } },
  } }
  _G.rex = {
    action = function(definition) actions[definition.name] = definition end,
    bind = function() end,
    client = { queue = function(action, args) queued[#queued + 1] = { action, args } end },
    json = { encode = function(value) encoded = value; return vim.json.encode(value) end },
    exec = function() return { ok = true } end,
    call = function(method, args)
      calls[#calls + 1] = { method, args }
      if method == "session.describe_block" then return { block = pane(args.block_id) } end
      if method == "server.status" then return { host_id = "host:local" } end
      if method == "client.inspect" then return { client = { info = { platform = "ios" },
        principal = { transport = "tailscale", kind = "tailscale" } } } end
      if method == "session.list_blocks" then return { blocks = blocks } end
      if method == "session.view" then return view end
      if method == "com.superlogical.terminal.size" then
        -- The Mac's request is newer but belongs to another client.
        local desired = { { client_id = "client:mac", columns = 116, rows = 43, updated_at = "2026-12-20T16:50:00+07:00" } }
        if requested[args.block_id] then
          desired[2] = { client_id = "client:ipad", columns = 191, rows = 54, updated_at = requested[args.block_id] }
        end
        return { columns = 191, rows = 54, owner = "client:ipad", desired = desired }
      end
      if method == "session.new_layer" then created = args; return { layer_id = "layer:new", block_ids = { "block:new" } } end
      if method == "session.set_layer_state" or method == "session.disown_block" then return {} end
      error(method)
    end,
  }
  local plugin = dofile(root .. "annotate.lua")
  plugin.setup({ ios_placement = "overlay", debug = true })
  local context = { session_id = "session:test", block_id = "block:server", client_id = "client:ipad", origin = "palette" }
  local function open(owned)
    blocks, created, encoded, queued = {}, nil, nil, {}
    for _, id in ipairs(owned) do blocks[#blocks + 1] = pane(id) end
    blocks[#blocks + 1] = pane("block:server")
    actions.annotate_open.run(context, {})
  end

  open({ "block:shown" })
  eq({ "block:shown", "window:shown", "window:shown" }, { encoded.block_id, encoded.window_id, created.window_id })
  eq({ { "session.select", { session_id = "session:test", window_id = "window:shown" } } }, queued)
  eq({ "block:shown", "block:server", "ipad" }, { encoded.debug.block_id, encoded.debug.server_block_id, encoded.debug.pane_from })

  -- Recorded next: once that view closed, the iPad kept the tab through three tab switches, and
  -- the server's focus stayed there. It asks for a pane's size each time it shows its tab.
  context.block_id = "block:shown"
  requested = { ["block:shown"] = "2026-12-20T16:43:19.336+07:00", ["block:other"] = "2026-12-20T16:43:39.114+07:00" }
  open({ "block:shown", "block:other" })
  eq({ "block:other", "window:other", "ipad-latest" }, { encoded.block_id, created.window_id, encoded.debug.pane_from })
  -- Times compare as times: a zone, or a fraction with its trailing zeros trimmed.
  requested = { ["block:shown"] = "2026-12-20T16:43:41+07:00", ["block:other"] = "2026-12-20T09:43:41.5Z" }
  open({ "block:shown", "block:other" })
  eq("block:other", encoded.block_id)
  requested["block:other"] = "2026-12-20T09:43:40.9Z"
  open({ "block:shown", "block:other" })
  eq("block:shown", encoded.block_id)
  -- No size requests, or the same time in two tabs: keep Rex's pane.
  requested = {}
  open({ "block:shown", "block:other" })
  eq({ "block:shown", "server" }, { encoded.block_id, encoded.debug.pane_from })
  requested = { ["block:shown"] = "2026-12-20T16:43:39+07:00", ["block:other"] = "2026-12-20T16:43:39+07:00" }
  open({ "block:shown", "block:other" })
  eq({ "block:shown", "server" }, { encoded.block_id, encoded.debug.pane_from })
  context.block_id = "block:server"

  -- In a split tab the iPad shows, the tab's focused pane is used, also when the iPad kept
  -- another tab: both of a tab's panes are sized together.
  open({ "block:left", "block:right" })
  eq("block:right", encoded.block_id)
  requested = { ["block:shown"] = "2026-12-20T16:43:19+07:00", ["block:left"] = "2026-12-20T16:43:48.231+07:00",
    ["block:right"] = "2026-12-20T16:43:48.231+07:00" }
  open({ "block:shown", "block:left", "block:right" })
  eq({ "block:right", "ipad-latest" }, { encoded.block_id, encoded.debug.pane_from })

  -- When the iPad owns Rex's pane, or owns none (an app that does not claim panes), Rex's pane is used.
  described["block:server"].owner = "client:ipad"
  open({})
  eq({ "block:server", "window:server" }, { encoded.block_id, created.window_id })
  described["block:server"].owner = "client:mac"
  open({})
  eq({ "block:server", "server" }, { encoded.block_id, encoded.debug.pane_from })
end)

test("an iPad overlay asks the app to show its tab again once it runs, unless focus moved on", function()
  local old_system, old_defer = vim.system, vim.defer_fn
  local calls, timers, focused, active, bounces = {}, {}, "block:overlay", "window:source", 0
  vim.defer_fn = function(fn, delay) timers[#timers + 1] = { fn = fn, delay = delay } end
  vim.system = function(command, options, on_exit)
    local method = command[6]
    calls[#calls + 1] = { method, vim.json.decode(options.stdin) }
    if method == "session.focus_block" then
      focused = vim.json.decode(options.stdin).block_id
      -- The app moves focus back to the source pane once more after it is taken back.
      if bounces > 0 then focused, bounces = "block:source", bounces - 1 end
    end
    local stdout = "{}"
    if method == "session.view" then
      stdout = vim.json.encode({ active_window_id = active, windows = {
        { window_id = "window:source", focused_block_id = focused } } })
    end
    on_exit({ code = 0, stdout = stdout })
  end
  local ok, err = pcall(function()
    local view = dofile(root .. "annotate_view.lua")
    local target = { ios = true, separate_tab = false, session_id = "session:test", window_id = "window:source",
      block_id = "block:source", client_id = "client:ipad" }
    -- Runs both delayed checks in turn and returns the Rex methods each one called.
    local function run()
      timers = {}
      view.refocus_ios(target, "block:overlay")
      local checks = {}
      for _, timer in ipairs(timers) do
        calls = {}
        timer.fn()
        vim.wait(100, function() return false end)
        checks[#checks + 1] = vim.tbl_map(function(call) return call[1] end, calls)
      end
      return checks
    end
    local select = { client_id = "client:ipad", action = "session.select",
      args = { session_id = "session:test", window_id = "window:source" }, timeout_ms = 3000 }

    -- Focus is on the new pane: show the tab again at 0.3 s and once more at 1.2 s.
    eq({ { "session.view", "client.perform" }, { "session.view", "client.perform" } }, run())
    eq({ 300, 1200 }, vim.tbl_map(function(timer) return timer.delay end, timers))
    eq(select, calls[2][2])

    -- The app moved focus back to the source pane: the first check takes it back, the later one never does.
    focused = "block:source"
    eq({ { "session.view", "session.focus_block", "client.perform" }, { "session.view", "client.perform" },
      { "session.view", "client.perform" } }, run())
    eq({ 300, 1200, 600 }, vim.tbl_map(function(timer) return timer.delay end, timers))

    -- Recorded on the iPad: the app moved it back again 0.57-0.82 s after the view opened, so a
    -- check 0.6 s after taking focus back takes it once more. Then it stays, and the tab is shown.
    focused, bounces = "block:source", 1
    eq({ { "session.view", "session.focus_block", "client.perform" }, { "session.view" },
      { "session.view", "session.focus_block", "client.perform" } }, run())
    eq("block:overlay", focused)
    -- Never a third time: by then the move may be yours.
    focused, bounces = "block:source", 2
    eq({ { "session.view", "session.focus_block", "client.perform" }, { "session.view" },
      { "session.view", "session.focus_block", "client.perform" } }, run())
    eq("block:source", focused)

    focused = "block:other" -- You picked another pane.
    eq({ { "session.view" }, { "session.view" } }, run())
    focused, active = "block:overlay", "window:other" -- You went to another tab.
    eq({ { "session.view" }, { "session.view" } }, run())

    for _, change in ipairs({ { ios = false }, { separate_tab = true }, { remote = true } }) do
      local saved = vim.deepcopy(target)
      for key, value in pairs(change) do target[key] = value end
      eq({}, run()) -- Mac, the iPad tab mode, and remote servers are left alone.
      target = saved
    end

    vim.system = function() error("rex: command not found") end
    timers = {}
    view.refocus_ios(target, "block:overlay")
    for _, timer in ipairs(timers) do timer.fn() end -- A missing rex CLI is ignored, not shown as an error.
  end)
  vim.system, vim.defer_fn = old_system, old_defer
  assert(ok, err)
end)

test("the debug record is written privately with no transcript text", function()
  local state = vim.fn.tempname()
  local old_state, old_data_home = vim.env.XDG_STATE_HOME, vim.env.XDG_DATA_HOME
  local previous = {}
  for _, item in ipairs(vim.api.nvim_get_autocmds({ event = "VimLeavePre" })) do previous[item.id] = true end
  vim.env.XDG_STATE_HOME, vim.env.XDG_DATA_HOME = state, state
  local ok, err = pcall(function()
    dofile(root .. "annotate_view.lua").start({ mode = "bookmarks", session_id = "session:test",
      block_id = "block:source", client_id = "client:ipad", clipboard = false,
      debug = { origin = "key", platform = "ios", block_id = "block:source" } })
    local path = state .. "/rex-annotation/debug.log"
    eq(448, vim.uv.fs_stat(state .. "/rex-annotation").mode % 512)
    eq(384, vim.uv.fs_stat(path).mode % 512)
    local record = vim.json.decode(vim.fn.readfile(path)[1])
    eq("bookmarks", record.mode)
    eq({ origin = "key", platform = "ios", block_id = "block:source" }, record.launch)
    assert(type(record.time) == "string")
    -- The log stays small: past 1 MiB it moves to debug.log.1 and starts again.
    vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })
    vim.fn.writefile({ string.rep("x", 1024 * 1024) }, path)
    dofile(root .. "annotate_view.lua").start({ mode = "bookmarks", session_id = "session:test",
      block_id = "block:source", client_id = "client:ipad", clipboard = false, debug = { origin = "palette" } })
    eq(1, #vim.fn.readfile(path))
    eq("palette", vim.json.decode(vim.fn.readfile(path)[1]).launch.origin)
    eq(384, vim.uv.fs_stat(path).mode % 512)
    assert(vim.uv.fs_stat(path .. ".1").size > 1024 * 1024)
  end)
  vim.env.XDG_STATE_HOME, vim.env.XDG_DATA_HOME = old_state, old_data_home
  for _, item in ipairs(vim.api.nvim_get_autocmds({ event = "VimLeavePre" })) do
    if not previous[item.id] then vim.api.nvim_del_autocmd(item.id) end
  end
  vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })
  vim.fn.delete(state, "rf")
  assert(ok, err)
end)

test("bookmark startup loads the private list without querying the current agent", function()
  local state = vim.fn.tempname()
  local old_data_home, old_system = vim.env.XDG_DATA_HOME, vim.system
  local previous = {}
  for _, item in ipairs(vim.api.nvim_get_autocmds({ event = "VimLeavePre" })) do previous[item.id] = true end
  vim.env.XDG_DATA_HOME = state
  vim.system = function(command, options)
    assert(command[1] ~= "rex", "bookmarks must not query an agent or Rex process API")
    -- This runs the real store. Its 5 s limit is for people waiting, not for a busy CI runner.
    return old_system(command, vim.tbl_extend("force", options, { timeout = 60000 }))
  end
  local ok, err = pcall(function()
    dofile(root .. "annotate_view.lua").start({ mode = "bookmarks", session_id = "session:test",
      block_id = "block:source", client_id = "client:local", clipboard = true })
    local opened = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    assert(opened:find("No bookmarks yet", 1, true), opened)
  end)
  vim.system, vim.env.XDG_DATA_HOME = old_system, old_data_home
  for _, item in ipairs(vim.api.nvim_get_autocmds({ event = "VimLeavePre" })) do
    if not previous[item.id] then vim.api.nvim_del_autocmd(item.id) end
  end
  vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })
  vim.fn.delete(state, "rf")
  assert(ok, err)
end)

test("launcher uses explicit source window, local client and an isolated Neovim argv", function()
  local action, bookmarks_action, created
  local host = "host:local"
  local client = { info = { platform = "macos" }, principal = { transport = "unix" } }
  local encoded
  local queued, active_ios = {}, true
  local bindings = {}
  _G.rex = {
    action = function(definition)
      if definition.name == "annotate_open" then action = definition end
      if definition.name == "bookmarks_open" then bookmarks_action = definition end
    end,
    bind = function(chord, name) bindings[chord] = name end,
    client = { queue = function(action, args) queued[#queued + 1] = { action, args } end },
    json = { encode = function(target) encoded = target; return vim.json.encode(target) end },
    exec = function() return { ok = true } end,
    call = function(method, args)
      if method == "session.describe_block" then return { block = { block_id = "block:source",
        creator_name = "com.superlogical.terminal", window_id = "window:source", host_id = host,
        owner = "client:remote-owner" } } end
      if method == "server.status" then return { host_id = "host:local" } end
      if method == "client.inspect" then
        if args.client_id == "client:home-only" then return nil, "client client:home-only not found" end
        return { client = client }
      end
      if method == "session.list_blocks" then return { blocks = {} } end
      if method == "session.view" and client.info.platform == "ios" then
        return { active_window_id = active_ios and "window:notes" or "window:source",
          windows = { { window_id = "window:source" }, { window_id = "window:notes" } } }
      end
      if method == "session.view" then return { windows = { { window_id = "window:source", layers = { {
        layout = { block_id = "block:source", rect = { 0.625, 0, 0.375, 1 } },
      } } } } } end
      if method == "session.new_layer" then created = args; return { layer_id = "layer:owned", block_ids = { "block:owned" } } end
      if method == "session.new_window" then created = args; return { window_id = "window:notes", block_ids = { "block:owned" } } end
      if method == "session.disown_block" then eq({ "block:owned" }, args.block_ids); return {} end
      error(method)
    end,
  }
  local xdg_config_home = vim.env.XDG_CONFIG_HOME
  vim.env.XDG_CONFIG_HOME = vim.fn.getcwd()
  dofile(root .. "annotate.lua").setup()
  eq("annotate_open", bindings["ctrl+s>o"])
  eq("bookmarks_open", bindings["ctrl+s>b"])
  eq(nil, bindings["ctrl+s>p"])
  assert(bookmarks_action)
  eq("annotate_open", bindings["cmd+shift+o"])
  eq("annotate_open", bindings["cmd+shift+[KeyO]"])
  eq("bookmarks_open", bindings["cmd+shift+b"])
  eq("bookmarks_open", bindings["cmd+shift+[KeyB]"])
  eq(nil, bindings["ctrl+s>shift+o"])
  bookmarks_action.run({ session_id = "session:test", block_id = "block:source", client_id = "client:local" }, {})
  eq("Bookmarks: block:source", created.layout.block.label)
  eq("window:source", created.window_id)
  eq("bookmarks", encoded.mode)
  assert(table.concat(created.layout.block.options.command, "\n"):find("annotate_view.lua", 1, true))
  eq({}, queued)
  created = nil
  eq(nil, bindings["ctrl+s>shift+a"])
  eq(nil, bindings["ctrl+s>a"])
  action.run({ session_id = "session:test", block_id = "block:source", client_id = "client:local" }, {})
  eq("window:source", created.window_id)
  eq("session:test", created.session_id)
  bounds_eq({ 0.25, 0.15, 0.5, 0.7 }, created.bounds)
  local options = created.layout.block.options
  eq("none", options.shell)
  eq(false, options.login)
  assert(vim.tbl_contains(options.command, "NONE"))
  assert(vim.tbl_contains(options.command, "--noplugin"))
  local command_text = table.concat(options.command, "\n")
  assert(command_text:find(root, 1, true), "launcher must resolve helpers from the standalone rex/ directory")
  assert(command_text:find("block:source", 1, true))
  eq(true, encoded.clipboard)
  eq({}, queued)
  -- The view gets the path of your own Lua file.
  local with_init = dofile(root .. "annotate.lua")
  for _, path in ipairs({ true, "~/keys.lua", "keys.lua" }) do
    local ok, err = pcall(with_init.setup, { init = path })
    assert(not ok and tostring(err):find("init must be the full path of a Lua file", 1, true), tostring(err))
  end
  with_init.setup({ init = "/tmp/my keys.lua" })
  action.run({ session_id = "session:test", block_id = "block:source", client_id = "client:local" }, {})
  eq("/tmp/my keys.lua", encoded.init)
  eq(#options.command, #created.layout.block.options.command)
  -- Remote macOS over Tailscale where ctx.client_id belongs to home server, falling back to source.owner.
  local remote_context = { session_id = "session:remote", block_id = "block:source", client_id = "client:home-only", server = "BiancoBox" }
  client = { info = { platform = "macos" }, principal = { transport = "tailscale", kind = "tailscale" } }
  action.run(remote_context, {})
  eq(nil, encoded.init) -- The file is not on that machine.
  eq("session:remote", created.session_id)
  eq(true, encoded.remote)
  eq(true, encoded.clipboard)
  assert(table.concat(created.layout.block.options.command, "\n"):find("~/.cache/rex-annotation/rex/annotate_view.lua", 1, true))
  local ios_context = { session_id = "session:test", block_id = "block:source", client_id = "client:ipad" }
  client = { info = { platform = "ios" }, principal = { transport = "tailscale", kind = "tailscale" } }
  action.run(ios_context, {})
  eq("Annotations", created.window_label)
  eq(true, created.focus)
  eq(nil, created.bounds)
  eq(true, encoded.separate_tab)
  eq(false, encoded.clipboard)
  eq("client:ipad", encoded.client_id)
  eq("block:source", encoded.block_id)
  eq({ { "client.tab.goto", { index = 2 } } }, queued)
  bookmarks_action.run(ios_context, {})
  eq("Bookmarks", created.window_label)
  eq(true, created.focus)
  eq("Bookmarks: block:source", created.layout.block.label)
  eq(false, encoded.clipboard)
  eq("bookmarks", encoded.mode)
  eq(2, #queued)
  active_ios = false
  action.run(ios_context, {})
  eq(2, #queued)
  local function refused(message)
    created = nil
    local ok, err = pcall(action.run, ios_context, {})
    eq(false, ok)
    eq(nil, created)
    assert(tostring(err):find(message, 1, true))
  end
  host = "host:other"
  refused("source pane to run on the Rex server host")
  host = "host:local"
  client.principal.tags = { "tag:worker" }
  refused("connected through Tailscale")
  client.principal = { transport = "tcp", kind = "anonymous" }
  refused("connected through Tailscale")
  client = { info = { platform = "macos" }, principal = { transport = "unix" } }
  local open = io.open
  io.open = function(path, ...)
    if path:find("annotate_view.lua", 1, true) then
      assert(path:find(root, 1, true), "launcher resolved an annotation helper outside standalone rex/")
      return nil, "missing fixture helper"
    end
    return open(path, ...)
  end
  created = nil
  local ok, err = pcall(action.run, { session_id = "session:test", block_id = "block:source", client_id = "client:local" }, {})
  io.open = open
  eq(false, ok)
  assert(tostring(err):find("annotate_view.lua", 1, true))
  eq(nil, created)
  vim.env.XDG_CONFIG_HOME = xdg_config_home
  _G.rex = nil
end)

test("unsupported or changed targets never receive input", function()
  for _, case in ipairs({ "unknown", "changed", "unbracketed", "controls" }) do
    local process = { foreground = { pid = 42, path = "/bin/codex", argv0 = "codex" } }
    local original = core.identity(process)
    if case == "unknown" then original = nil end
    if case == "changed" then process.foreground.pid = 43 end
    local sent = false
    local ok = pcall(core.insert, function(method)
      if method == "com.superlogical.terminal.process" then return process end
      if method == "com.superlogical.terminal.modes" then return { modes = { { number = 2004, set = case ~= "unbracketed" } } } end
      sent = true; return {}
    end, { session_id = "session:test", block_id = "block:source" }, original,
      case == "controls" and "hello\27[201~" or "quote\ncomment")
    eq(false, ok)
    eq(false, sent)
  end
end)

test("an ambiguous paste failure is attempted once and propagated", function()
  local process = { foreground = { pid = 42, path = "/bin/codex" } }
  local sent = 0
  local ok = pcall(core.insert, function(method)
    if method == "com.superlogical.terminal.process" then return process end
    if method == "com.superlogical.terminal.modes" then return { modes = { { number = 2004, set = true } } } end
    sent = sent + 1; error("timeout")
  end, { session_id = "s", block_id = "b" }, core.identity(process), "hello")
  eq(false, ok); eq(1, sent)
end)

test("capture refuses oversized, stalled, and changed snapshots", function()
  for _, case in ipairs({ "oversized", "stalled", "changed" }) do
    local calls = 0
    local ok = pcall(core.capture, function()
      calls = calls + 1
      if calls == 1 then return { content = "abc", total = case == "oversized" and 999 or 6, id = 17 } end
      return { id = case == "changed" and 18 or 17, data = "", eof = false }
    end, { session_id = "s", block_id = "b" }, 10)
    eq(false, ok)
    assert(calls <= 2)
  end
end)

test("installed process variants are recognized without reading credentials or arguments", function()
  for _, case in ipairs({
    { "Pi", { pid = 1, path = "/bin/node", argv0 = "pi" } },
    { "Codex", { pid = 2, path = "/opt/codex" } },
    { "Claude Code", { pid = 3, path = "/home/me/.local/share/claude/versions/2.1.322" } },
    { "Claude Code", { pid = 4, path = "/bin/claude" } },
  }) do eq(case[1], core.identity({ foreground = case[2] }).agent) end
  eq(nil, core.identity({ foreground = { pid = 5, path = "/bin/zsh" } }))
end)

test("V, reversed Unicode selection, search, preview, and explicit copy use the same payload", function()
  local view = dofile(root .. "annotate_view.lua")
  local copied = {}
  local session = view.open("é猫 x\nneedle line\nend", { block_id = "b" }, {
    copy = function(payload) copied[#copied + 1] = payload end,
  })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("lvh" .. vim.keycode("<CR>") .. "unicode" .. vim.keycode("<CR>"), "xt")
  assert(session:payload():find("> é猫", 1, true))
  vim.fn.feedkeys("/needle" .. vim.keycode("<CR>") .. "V" .. vim.keycode("<CR>") .. "linewise" .. vim.keycode("<CR>"), "xt")
  assert(session:payload():find("> needle line\n\nFeedback: linewise", 1, true))
  eq(0, #copied)
  vim.fn.feedkeys("py", "xt")
  eq(session:payload(), table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"))
  eq({ session:payload() }, copied)
  eq(true, vim.api.nvim_buf_is_valid(session.source)) -- Copy leaves the overlay open.
  session:close(true)
end)

test("canceling a new comment preserves the selection and prior annotations", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("alpha beta", { block_id = "b" }, {})
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("v4l" .. vim.keycode("<CR>") .. vim.keycode("<Esc>") .. "q", "xt")
  eq("", session:payload())
  eq("v", vim.fn.mode())
  eq({ 1, 4 }, vim.api.nvim_win_get_cursor(0))
  vim.cmd.normal({ args = { vim.keycode("<Esc>") }, bang = true })
  session:close(true)
end)

test("notes can be edited and removed through the picker without altering quotes", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("alpha beta", { block_id = "b" }, {})
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("v4l" .. vim.keycode("<CR>") .. "first" .. vim.keycode("<CR>"), "xt")
  local cursor = vim.api.nvim_win_get_cursor(0)
  vim.fn.feedkeys("m" .. vim.keycode("<CR><Esc>") .. "gg0Cupdated" .. vim.keycode("<CR>"), "xt")
  assert(session:payload():find("> alpha\n\nFeedback: updated", 1, true))
  eq({ "[1] L1:1  updated" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys("xq", "xt")
  eq(1, #session.draft.notes)
  vim.fn.feedkeys("xx", "xt")
  eq("", session:payload())
  eq({ "No annotations left. Press q or Esc to go back." }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys(vim.keycode("<Esc>"), "xt")
  eq(session.source, vim.api.nvim_get_current_buf())
  eq(cursor, vim.api.nvim_win_get_cursor(0))
  session:close(true)
end)

test("discard warning keeps notes open and a failed copy preserves the draft", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("alpha", { block_id = "b" }, { copy = function() error("clipboard unavailable") end })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("v4l" .. vim.keycode("<CR>") .. "note" .. vim.keycode("<CR>"), "xt")
  local payload = session:payload()
  vim.fn.feedkeys("y", "xt")
  eq(payload, session:payload())
  local confirm = vim.fn.confirm
  vim.fn.confirm = function() return 1 end
  eq(false, session:close())
  eq(payload, session:payload())
  vim.fn.confirm = function() return 2 end
  eq(true, session:close())
  vim.fn.confirm = confirm
end)

test("first-page truncation without a continuation is refused", function()
  local ok = pcall(core.capture, function() return { content = "abc", total = 6, eof = false } end,
    { session_id = "s", block_id = "b" })
  eq(false, ok)
end)

test("identical quotes on one line retain distinct byte ranges", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("same same", { block_id = "b" }, {})
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("v3l" .. vim.keycode("<CR>") .. "first" .. vim.keycode("<CR>"), "xt")
  vim.fn.feedkeys("wv3l" .. vim.keycode("<CR>") .. "second" .. vim.keycode("<CR>"), "xt")
  eq({ 1, 0, 1, 4 }, vim.list_slice(session.draft.notes[1].range, 1, 4))
  eq({ 1, 5, 1, 9 }, vim.list_slice(session.draft.notes[2].range, 1, 4))
  session:close(true)
end)

test("closing a comment window cannot strand the editor or silently lose edits", function()
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("alpha beta", { block_id = "b" }, {})
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("v4l" .. vim.keycode("<CR>") .. "unsaved" .. vim.keycode("<Esc>"), "xt")
  local closed = pcall(vim.cmd.close)
  eq(false, closed) -- Native close refuses an unsaved comment.
  local confirm = vim.fn.confirm
  vim.fn.confirm = function() return 2 end
  vim.cmd("q!") -- Explicitly discard the comment through the native exit path.
  vim.fn.confirm = confirm
  vim.wait(20, function() return vim.api.nvim_get_current_buf() == session.source end)
  vim.fn.feedkeys("gv" .. vim.keycode("<CR>") .. "later" .. vim.keycode("<CR>"), "xt")
  assert(session:payload():find("Feedback: later", 1, true))
  session:close(true)
end)

test("overlay is centered at half the Rex window width regardless of the source", function()
  local target = { session_id = "s", window_id = "w", block_id = "target" }
  local window = { window_id = "w", layers = {
    { kind = "tiled", layout = { split = {
      before = { block_id = "other", rect = { 0, 0, 0.4, 1 } },
      after = { split = {
        before = { block_id = "above", rect = { 0.4, 0, 0.6, 0.25 } },
        after = { block_id = "target", rect = { 0.4, 0.25, 0.6, 0.75 } },
      } },
    } } },
  } }
  local bounds = core.overlay_bounds({ windows = { { window_id = "unrelated" }, window } }, target)
  bounds_eq({ 0.25, 0.15, 0.5, 0.7 }, bounds)
  window.layers = { { kind = "floating", bounds = { 0.2, 0.1, 0.45, 0.6 },
    layout = { block_id = "target", rect = { 0.2, 0.1, 0.45, 0.6 } } } }
  bounds = core.overlay_bounds({ windows = { window } }, target)
  bounds_eq({ 0.25, 0.15, 0.5, 0.7 }, bounds)
  bounds_eq({ 0.2, 0.1, 0.6, 0.8 }, core.overlay_bounds({ windows = { window } }, target, { width = 0.6, height = 0.8 }))
  bounds_eq({ 0.1, 0.1, 0.8, 0.8 }, core.overlay_bounds({ windows = { window } }, target, { 0.1, 0.1, 0.8, 0.8 }))
  window.zoomed_block_id = "target"
  bounds_eq({ 0.25, 0.15, 0.5, 0.7 }, core.overlay_bounds({ windows = { window } }, target))
  eq(false, pcall(core.overlay_bounds, { windows = {} }, target))
end)

test("exit restores the captured target only while this overlay and window still have focus", function()
  local target = { session_id = "s", window_id = "w", block_id = "target" }
  local source = { block_id = "target", rect = { 0, 0, 0.375, 1 } }
  local window = { window_id = "w", focused_block_id = "overlay", layers = { { layout = source } } }
  local view = { active_window_id = "w", windows = { window } }
  local focused = {}
  local function call(method, args)
    if method == "session.view" then eq("s", args.session_id); return view end
    eq("session.focus_block", method)
    focused[#focused + 1] = args
    return {}
  end
  eq(true, core.restore_focus(call, target, "overlay"))
  eq({ { session_id = "s", block_id = "target" } }, focused)
  focused = {}
  window.focused_block_id = "other"
  eq(false, core.restore_focus(call, target, "overlay"))
  window.focused_block_id = "overlay"
  view.active_window_id = "another-window"
  eq(false, core.restore_focus(call, target, "overlay"))
  view.active_window_id = "w"
  source.block_id = "replacement"
  eq(false, core.restore_focus(call, target, "overlay"))
  eq({}, focused)
  source.block_id = "target"
  target.separate_tab = true
  window.focused_block_id = "target"
  view.windows[2] = { window_id = "notes", focused_block_id = "overlay" }
  view.active_window_id = "notes"
  eq(true, core.restore_focus(call, target, "overlay"))
  eq({ { session_id = "s", block_id = "target" } }, focused)
  view.active_window_id = "w"
  eq(false, core.restore_focus(call, target, "overlay"))
end)

test("copy and insert receive identical multiline Unicode and pipe content", function()
  local view = dofile(root .. "annotate_view.lua")
  local copied, inserted
  local session = view.open("a | b\né猫", { block_id = "b" }, {
    copy = function(value) copied = value end, insert = function(value) inserted = value end,
  })
  vim.fn.feedkeys("gg0Vj" .. vim.keycode("<CR>") .. "note" .. vim.keycode("<S-CR>") .. "next line" .. vim.keycode("<CR>"), "xt")
  local confirm = vim.fn.confirm
  vim.fn.confirm = function() return 2 end
  vim.fn.feedkeys("y" .. vim.keycode("<S-CR>"), "xt")
  vim.fn.confirm = confirm
  eq(session:payload(), copied); eq(copied, inserted)
  assert(inserted:find("a | b", 1, true) and inserted:find("note\nnext line", 1, true))
  eq(false, vim.api.nvim_buf_is_valid(session.source)) -- Successful insertion auto-closes.
  session:close(true)
end)

test("startup failure displays multiline actionable errors without a scratch-buffer crash", function()
  local view = dofile(root .. "annotate_view.lua")
  local system = vim.system
  vim.system = function() return { wait = function() return { code = 1, stderr = "underlying failure\ntrace detail" } end } end
  local ok, err = pcall(view.start, { session_id = "session:test", block_id = "block:source" })
  vim.system = system
  assert(ok, err)
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  eq("Rex Annotate could not open:", lines[1])
  local displayed = table.concat(lines, "\n")
  assert(displayed:find("underlying failure", 1, true), vim.inspect(lines))
  assert(displayed:find("trace detail", 1, true), "remaining error lines were lost: " .. vim.inspect(lines))
  eq("Press q to close. No input was sent.", lines[#lines])
  assert(not displayed:find("replacement string", 1, true), displayed)
  local quit = vim.fn.maparg("q", "n", false, true)
  eq(1, quit.buffer)
  assert(type(quit.callback) == "function")
end)

test("Antigravity agy process is recognized and single-reply drafts omit Terminal annotations header", function()
  local identity = core.identity({ foreground = { pid = 99, path = "/Users/mike/.local/bin/agy", argv0 = "agy" } })
  eq("Antigravity", identity and identity.agent)
  local unlinked = core.identity({ foreground = { pid = 99, name = "agy", argv0 = "/Users/mike/.local/bin/agy" } })
  eq("Antigravity", unlinked and unlinked.agent)
  local upgraded = core.identity({ foreground = { pid = 99, path = "/Users/mike/.local/bin/agy.1796892061610026000.old" } })
  eq("Antigravity", upgraded and upgraded.agent)
  local opencode = core.identity({ foreground = { pid = 100, path = "/Users/mike/.opencode/bin/opencode", argv0 = "opencode" } })
  eq("OpenCode", opencode and opencode.agent)
  local opencode_unlinked = core.identity({ foreground = { pid = 100, name = "opencode", argv0 = "opencode" } })
  eq("OpenCode", opencode_unlinked and opencode_unlinked.agent)
  local drafts = core.reply_drafts("b", 2)
  drafts.for_reply(1):add("Drop old table", "Keep it")
  eq("> Drop old table\n\nFeedback: Keep it", drafts.format())
  local custom = core.reply_drafts("b", 2, "## Notes")
  custom.for_reply(1):add("Drop old table", "Keep it")
  eq("## Notes\n\n> Drop old table\n\nFeedback: Keep it", custom.format())
end)

test("reply picker shows a live preview split that follows cursor movement and closes cleanly", function()
  vim.cmd("only")
  local view = dofile(root .. "annotate_view.lua")
  local quits = 0
  local picker = view.pick_replies({
    { timestamp = "2026-12-06T12:00:00Z", text = "## Older\nBody of older reply" },
    { timestamp = "2026-12-06T13:00:00Z", text = "## Newest\nBody of newest reply" },
  }, { block_id = "b" }, { quit = function() quits = quits + 1 end }, "Antigravity")
  local wins = vim.api.nvim_tabpage_list_wins(0)
  eq(2, #wins)
  local preview_buf = vim.api.nvim_win_get_buf(wins[2])
  eq({ "## Newest", "Body of newest reply" }, vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false))
  vim.fn.feedkeys("j", "xt")
  vim.cmd("doautocmd CursorMoved")
  preview_buf = vim.api.nvim_win_get_buf(wins[2]) -- Each reply keeps its own drawn buffer.
  eq({ "## Older", "Body of older reply" }, vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false))
  local session = picker.select(3)
  eq(2, #vim.api.nvim_tabpage_list_wins(0)) -- header + reply view, preview split closed
  assert(session:close(false, true))
  eq(2, #vim.api.nvim_tabpage_list_wins(0)) -- picker + reopened preview split
  vim.fn.feedkeys(vim.keycode("<Esc>"), "xt")
  eq(1, quits)
  eq(1, #vim.api.nvim_tabpage_list_wins(0))
end)

test("picker updates reply rows asynchronously from summarizer, caches to disk, and preserves extmarks", function()
  vim.cmd("only")
  local summary = dofile(root .. "annotate_summary.lua")
  eq("Refactored plugin for Amber", summary.clean_summary('  - Summary: "Refactored plugin for Amber"\nSecond line ignored'))
  eq(nil, summary.clean_summary("   \n  "))

  local view = dofile(root .. "annotate_view.lua")
  local cache_home = vim.fn.tempname()
  local state_home = vim.fn.tempname()
  local calls = {}
  local pending_callbacks = {}
  local fake_system = function(cmd, opts, on_exit)
    calls[#calls + 1] = { cmd = cmd, stdin = opts.stdin }
    pending_callbacks[#pending_callbacks + 1] = on_exit
    return { kill = function() end }
  end
  local replies = {
    { id = "r1", timestamp = "2026-12-06T12:00:00Z", text = "## 1. Summary\nInstalled rex-annotation via Homebrew." },
    { id = "r2", timestamp = "2026-12-06T13:00:00Z", text = "## 1. Summary\nAdded Antigravity harness support and live preview." },
  }
  local picker = view.pick_replies(replies, {
    block_id = "b",
    summary = { cache_home = cache_home, system = fake_system, concurrency = 2 },
  }, { quit = function() end }, "Antigravity", "conv-summary-test", state_home)

  -- Frame 0 shows raw excerpts while 2 async jobs are pending.
  local lines_before = vim.api.nvim_buf_get_lines(picker.picker, 0, -1, false)
  assert(lines_before[3]:find("## 1. Summary", 1, true), lines_before[3])
  eq(2, #calls)

  -- Complete job 1 (newest reply, row 3) with a summary and job 2 (older reply, row 4) with a failure.
  pending_callbacks[1]({ code = 0, stdout = '"Added Antigravity support and live picker preview"\n' })
  pending_callbacks[2]({ code = 1, stdout = "" })
  vim.wait(200, function()
    return vim.api.nvim_buf_get_lines(picker.picker, 2, 3, false)[1]:find("Added Antigravity support", 1, true) ~= nil
  end, 10)

  local lines_after = vim.api.nvim_buf_get_lines(picker.picker, 0, -1, false)
  assert(lines_after[3]:find("Added Antigravity support and live picker preview", 1, true), lines_after[3])
  -- Failed job keeps raw excerpt untouched.
  assert(lines_after[4]:find("## 1. Summary", 1, true), lines_after[4])
  vim.fn.feedkeys("q", "xt")

  -- Second open hits disk cache for r2 immediately (only r1 needs a fresh call).
  calls = {}
  pending_callbacks = {}
  local picker2 = view.pick_replies(replies, {
    block_id = "b",
    summary = { cache_home = cache_home, system = fake_system, concurrency = 2 },
  }, { quit = function() end }, "Antigravity", "conv-summary-test", state_home)
  local cached_lines = vim.api.nvim_buf_get_lines(picker2.picker, 0, -1, false)
  assert(cached_lines[3]:find("Added Antigravity support and live picker preview", 1, true), cached_lines[3])
  eq(1, #calls)
  vim.fn.feedkeys("q", "xt")
  vim.fn.delete(cache_home, "rf")
  vim.fn.delete(state_home, "rf")
end)

test("your-last-message divider sits between replies newer and older than your last message", function()
  local view = dofile(root .. "annotate_view.lua")
  local state = vim.fn.tempname()
  local namespace = vim.api.nvim_create_namespace("rex-annotate-picker-last-message")
  local function open(last, target, replies)
    replies = replies or vim.tbl_map(function(id) return { id = id, text = "Reply " .. id } end, { "A", "B", "C", "D" })
    return view.pick_replies(replies, target or { block_id = "b" }, { quit = function() end }, "Codex",
      "thread-last-message", state, { last_message = last, show_preview = false })
  end
  local function marks(picker)
    return vim.tbl_map(function(mark)
      return { line = vim.api.nvim_buf_get_lines(picker.picker, mark[2], mark[2] + 1, false)[1],
        above = mark[4].virt_lines_above, text = mark[4].virt_lines[1][1][1] }
    end, vim.api.nvim_buf_get_extmarks(picker.picker, namespace, 0, -1, { details = true }))
  end
  local function close(picker) vim.api.nvim_buf_delete(picker.picker, { force = true }) end
  local ok, err = pcall(function()
    local picker = open({ id = "m", afterReplies = 2 })
    eq({ { line = "     ? │       │ Reply B", above = true, text = "── Your last message ──" } }, marks(picker))
    close(picker)
    picker = open({ id = "m", afterReplies = 4 }) -- No answer yet: the divider tops the list.
    eq({ { line = "     ? │       │ Reply D", above = true, text = "── Your last message ──" } }, marks(picker))
    close(picker)
    picker = open({ id = "m", afterReplies = 0 }) -- Every reply is newer: the divider ends the list.
    eq({ { line = "     ? │       │ Reply A", above = false, text = "── Your last message ──" } }, marks(picker))
    close(picker)
    for _, invalid in ipairs({ false, { id = "m", afterReplies = -1 }, { id = "m", afterReplies = "2" } }) do
      picker = open(invalid or nil)
      eq({}, marks(picker))
      close(picker)
    end
    picker = open({ id = "m", timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 300), afterReplies = 2 })
    eq("── Your last message · 5m ──", marks(picker)[1].text)
    close(picker)

    -- A summary that rewrites the divider's row keeps the divider in place.
    local callbacks = {}
    local fake_system = function(_, _, on_exit)
      callbacks[#callbacks + 1] = on_exit
      return { kill = function() end }
    end
    picker = open({ id = "m", afterReplies = 1 }, { block_id = "b",
      summary = { cache_home = vim.fn.tempname(), system = fake_system, concurrency = 2 } }, {
      { id = "r1", timestamp = "2026-12-06T12:00:00Z", text = "Older reply" },
      { id = "r2", timestamp = "2026-12-06T13:00:00Z", text = "Newer reply" },
    })
    callbacks[2]({ code = 0, stdout = '"Summarized older reply"\n' })
    vim.wait(200, function()
      return vim.api.nvim_buf_get_lines(picker.picker, 3, 4, false)[1]:find("Summarized", 1, true) ~= nil
    end, 10)
    local after = marks(picker)
    eq(1, #after)
    assert(after[1].line:find("Summarized older reply", 1, true), after[1].line)
    close(picker)
  end)
  vim.fn.delete(state, "rf")
  assert(ok, err)
end)

test("the terminal theme sets no color of its own and leaves the background to the terminal", function()
  local theme = dofile(root .. "annotate_theme.lua")
  local colors, wrong, mode = 0, {}, nil
  local set = vim.api.nvim_set_hl
  vim.api.nvim_set_hl = function(ns, group, spec)
    if spec.fg or spec.bg or (group == "Normal" and next(spec)) then wrong[#wrong + 1] = group end
    if spec.ctermfg or spec.ctermbg then colors = colors + 1 end
    -- Rex may take 232-255 from its theme, so no background uses them, and no text on a light background.
    local limit = mode == "light" and 16 or 256
    if (tonumber(spec.ctermbg) or 0) > 15 or (tonumber(spec.ctermfg) or 0) >= limit then wrong[#wrong + 1] = group end
    set(ns, group, spec)
  end
  theme.use("terminal")
  for _, background in ipairs({ "light", "dark" }) do
    mode = background
    theme.apply(background)
  end
  vim.api.nvim_set_hl = set
  eq({}, wrong)
  assert(colors > 100, colors)
  eq(false, vim.o.termguicolors)
  eq(4, vim.api.nvim_get_hl(0, { name = "RexMarkdownHeading" }).ctermfg) -- The terminal's blue.
  for _, group in ipairs({ "Visual", "Search", "CurSearch" }) do
    eq(true, vim.api.nvim_get_hl(0, { name = group }).cterm.reverse, group)
  end
  for _, group in ipairs({ "RexAnnotateHeader", "StatusLine", "NormalFloat", "RexMarkdownCode", "RenderMarkdownH1Bg" }) do
    eq(nil, vim.api.nvim_get_hl(0, { name = group }).ctermbg, group)
  end
  eq(false, (pcall(theme.use, "blue")))
  theme.use()
  theme.apply()
  eq(true, vim.o.termguicolors)
end)

test("bundled theme applies dark and light palettes without external plugins", function()
  local theme = dofile(root .. "annotate_theme.lua")
  theme.apply("dark")
  eq(true, vim.o.termguicolors)
  local dark_normal = vim.api.nvim_get_hl(0, { name = "Normal" })
  local dark_heading = vim.api.nvim_get_hl(0, { name = "RexMarkdownHeading" })
  eq(0x161922, dark_normal.bg)
  eq(0x7aa2f7, dark_heading.fg)
  eq(true, dark_heading.bold)
  theme.apply("light")
  local light_normal = vim.api.nvim_get_hl(0, { name = "Normal" })
  eq(0xf8f9fc, light_normal.bg)
  theme.apply("dark")
end)

test("Markdown heading jumps navigate ATX headings, skip fenced code comments, and work in Visual mode", function()
  vim.cmd("only")
  local view = dofile(root .. "annotate_view.lua")
  local doc = table.concat({
    "Intro",
    "## First",
    "```python",
    "# comment inside fence",
    "```",
    "### Second",
    "body",
    "## Third",
    "tail",
  }, "\n")
  local session = view.open(doc, { block_id = "b" }, {}, "Antigravity REPLY", function() return true end)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("]]", "xt")
  eq(2, vim.api.nvim_win_get_cursor(0)[1])
  vim.fn.feedkeys("]]", "xt")
  eq(6, vim.api.nvim_win_get_cursor(0)[1]) -- skipped line 4 inside fenced code
  vim.fn.feedkeys("]h", "xt")
  eq(8, vim.api.nvim_win_get_cursor(0)[1])
  vim.fn.feedkeys("]]", "xt")
  eq(2, vim.api.nvim_win_get_cursor(0)[1]) -- wrapped cleanly to first heading
  vim.fn.feedkeys("[[", "xt")
  eq(8, vim.api.nvim_win_get_cursor(0)[1]) -- wrapped cleanly to last heading
  vim.fn.feedkeys("2[h", "xt")
  eq(2, vim.api.nvim_win_get_cursor(0)[1]) -- count=2 jumps back 2 headings
  -- Visual mode extends to next heading and clamps to EOF without wrapping backward.
  vim.api.nvim_win_set_cursor(0, { 6, 0 })
  vim.fn.feedkeys("V]]", "xt")
  eq(8, vim.api.nvim_win_get_cursor(0)[1])
  vim.fn.feedkeys("]]", "xt")
  eq(9, vim.api.nvim_win_get_cursor(0)[1])
  vim.fn.feedkeys(vim.keycode("<Esc>"), "xt")
  session:close(true)
end)

test("general comments, file:// quote cleanup, prompt-aware summarizer, and picker preview scrolling", function()
  vim.cmd("only")
  -- 1. file:// URLs stripped in reply quotes while https:// links stay intact.
  local drafts = core.reply_drafts("b", 1)
  local d = drafts.for_reply(1)
  d:add("Updated [config.jsonnet](file:///Users/mike/foo/config.jsonnet) and [docs](https://example.com/)", "Looks good")
  d:add_general("Proceed with Option B after those changes.")
  eq("> Updated config.jsonnet and [docs](https://example.com/)\n\nFeedback: Looks good\n\nProceed with Option B after those changes.",
    drafts.format())

  -- 2. General comment via `c` in reply view + visible in `m` manager without range errors.
  local view = dofile(root .. "annotate_view.lua")
  local session = view.open("Line one\nLine two", { block_id = "b" }, {}, "Antigravity REPLY", function() return true end)
  local function header() return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(vim.fn.win_getid(1)), 0, -1, false) end
  local plain = header()
  vim.fn.feedkeys("cOverall looks great" .. vim.keycode("<CR>"), "xt")
  eq(1, #session.draft.notes)
  eq(vim.list_extend(vim.deepcopy(plain), { "[1] General  Overall looks great" }), header())
  eq(#plain + 1, vim.api.nvim_win_get_height(vim.fn.win_getid(1)))
  eq(true, session.draft.notes[1].general)
  assert(session:payload():find("Overall looks great", 1, true))
  vim.fn.feedkeys("m", "xt")
  eq({ "[1] General  Overall looks great" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
  vim.fn.feedkeys("xx", "xt")
  vim.fn.feedkeys("q", "xt")
  eq(plain, header()) -- Gone with the comment.
  local function add(comment) -- As if pasted: typing a long text is slow.
    session.draft:add_general(comment)
    vim.api.nvim_exec_autocmds("VimResized", {})
  end
  for index = 1, 3 do add("Comment " .. index) end
  eq({ "[2] General  Comment 1", "[3] General  Comment 2", "[4] General  Comment 3" }, vim.list_slice(header(), #plain + 1))
  add(("a long log\n"):rep(2000))
  eq({ "+1 more · m manage", "[3] General  Comment 2", "[4] General  Comment 3" }, vim.list_slice(header(), #plain + 1, #plain + 3))
  local width = vim.api.nvim_win_get_width(vim.fn.win_getid(1))
  eq({ ("[5] General  " .. ("a long log "):rep(100)):sub(1, width) }, vim.list_slice(header(), #plain + 4))
  session:close(true)

  -- 3. Prompt-aware summarizer input includes User request context.
  local summary = dofile(root .. "annotate_summary.lua")
  local prepared = summary.prepare_prompt({ prompt = "Fix the wrapping bug", text = "Enabled linebreak and breakindent." })
  assert(prepared:find("User request: Fix the wrapping bug", 1, true), prepared)
  assert(prepared:find("Assistant reply:\nEnabled linebreak", 1, true), prepared)

  -- 4. Picker Ctrl+D / Ctrl+U scrolls live preview split without moving picker cursor.
  vim.cmd("only")
  local long_lines = {}
  for i = 1, 60 do long_lines[i] = "Line " .. i end
  local picker = view.pick_replies({
    { timestamp = "2026-12-06T13:00:00Z", text = table.concat(long_lines, "\n") },
  }, { block_id = "b" }, { quit = function() end }, "Antigravity")
  local wins = vim.api.nvim_tabpage_list_wins(0)
  eq(2, #wins)
  local preview_win = wins[2]
  local top_before = vim.api.nvim_win_call(preview_win, function() return vim.fn.line("w0") end)
  vim.fn.feedkeys(vim.keycode("<C-d>"), "xt")
  local top_after = vim.api.nvim_win_call(preview_win, function() return vim.fn.line("w0") end)
  assert(top_after > top_before, "expected Ctrl+D to scroll preview window")
  vim.fn.feedkeys(vim.keycode("<C-u>"), "xt")
  local top_back = vim.api.nvim_win_call(preview_win, function() return vim.fn.line("w0") end)
  eq(top_before, top_back)
  vim.fn.feedkeys(vim.keycode("<Esc>"), "xt")
end)

test("Visual y copies selected text to clipboard without creating an annotation", function()
  vim.cmd("only")
  local view = dofile(root .. "annotate_view.lua")
  local copied
  local session = view.open("first line\nsecond line\nthird line", { block_id = "b" }, {
    copy = function(value) copied = value end,
  })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.feedkeys("v4ly", "xt")
  eq("first", copied)
  eq(0, #session.draft.notes)
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.fn.feedkeys("Vjy", "xt")
  eq("second line\nthird line", copied)
  eq(0, #session.draft.notes)
  session:close(true)
end)

test("optional render-markdown.nvim activates when installed, uses conceallevel=2, and falls back when disabled", function()
  vim.cmd("only")
  local md = dofile(root .. "annotate_markdown.lua")
  local buf = vim.api.nvim_create_buf(false, true)
  local lines = { "## Heading", "- item", "", "```lua", "local x = 1", "```" }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  -- Disabled explicitly falls back to built-in highlighter.
  eq(false, md.apply_rich(buf, lines, false))
  local fallback_ns = vim.api.nvim_get_namespaces()["rex-annotate-markdown"]
  assert(#vim.api.nvim_buf_get_extmarks(buf, fallback_ns, 0, -1, {}) > 0)
  -- Enabled uses render-markdown.nvim when locally installed (or cleanly falls back on hosts without it).
  local used = md.apply_rich(buf, lines, true)
  vim.wait(30)
  if used then
    eq("markdown", vim.bo[buf].filetype)
    eq(2, vim.wo[0].conceallevel)
    assert(#vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, {}) > 0)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("narrow-window reply detail keeps wrapped table cells aligned, preserves long-link wrap, and keeps selection bytes", function()
  vim.cmd("only")
  -- screenchar() needs an actual screen grid, not the suite's headless -l process.
  local child = vim.fn.jobstart({ vim.v.progpath, "--embed", "--noplugin", "-u", "NONE", "-i", "NONE", "-n" }, { rpc = true })
  local function check_grid()
    local function eq(expected, actual) assert(vim.deep_equal(expected, actual), vim.inspect(actual)) end
    local view = dofile(vim.fn.getcwd() .. "/rex/annotate_view.lua")
    local long_url = "https://example.com/" .. string.rep("very-long-segment/", 8) .. "file.lua#L10-L20"
    local row2 = "| 2 | Wait | **Start:** R01 R02 R03 R04 R05 R06 R07 R08 R09 R10 R11 R12 R13 R14 R15 R16 R17 R18 R19 R20 R21 R22 R23 R24 R25 R26 R27 R28 R29 R30 R31 R32 R33 R34 R35 R36 R37 R38 R39 R40 R41 R42 R43 R44 R45 R46 R47 R48 R49 R50 R51 R52 R53 R54 R55 R56 R57 R58 <br> `note` |"
    local text = table.concat({
      "Synthetic reply with [annotate_markdown.lua](" .. long_url .. ") and enough trailing prose to confirm soft wrapping uses the full window width cleanly.",
      "",
      "| Step | Action | Details |",
      "| --- | --- | --- |",
      "| 1 | Choose an item | Ready |",
      row2,
      "| 3 | Wait for the next response from the operator | Finished |",
      "",
      "End.",
    }, "\n")
    local session = view.open(text, { block_id = "b", render_markdown = true }, {}, "PI REPLY", function() return true end)
    -- Place cursor off the link line and table so rendered concealment applies.
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.wait(80)
    vim.cmd("redraw!")
    -- Rich mode sets the source filetype; the fallback decorates plain text.
    -- Do not use the option under test to decide whether to assert on it.
    if vim.bo[session.source].filetype == "markdown" then
      eq(2, vim.wo[0].conceallevel)
      local details_col, continuation_col, link_line_width
      for r = 1, 24 do
        local row_chars = {}
        for c = 1, 112 do
          row_chars[c] = vim.fn.nr2char(vim.fn.screenchar(r, c))
        end
        local s = table.concat(row_chars):gsub("%s+$", "")
        if not link_line_width and s:find("Synthetic reply with", 1, true) then
          link_line_width = vim.fn.strdisplaywidth(s)
        end
        local dc = s:find("Details", 1, true)
        if dc then details_col = vim.fn.strdisplaywidth(s:sub(1, dc - 1)) + 1 end
        local rc = s:find("R%d%d")
        if rc and not continuation_col and not s:find("R01", 1, true) then
          continuation_col = vim.fn.strdisplaywidth(s:sub(1, rc - 1)) + 1
        end
      end
      assert(details_col and continuation_col, "Expected table header and a wrapped continuation on screen")
      eq(details_col, continuation_col)
      assert(link_line_width and link_line_width >= 90,
        "Expected long-link line to fill width instead of wrapping prematurely (got " .. tostring(link_line_width) .. ")")
    end
    -- Visual selection on the wrapped table row must still capture exact raw Markdown bytes.
    vim.api.nvim_win_set_cursor(0, { 6, 0 })
    vim.fn.feedkeys("V\r", "xt")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Keep cell aligned" })
    vim.fn.feedkeys("\r", "xt")
    eq(1, #session.draft.notes)
    eq(row2 .. "\n", session.draft.notes[1].quote)
    session:close(true)
  end
  local ok, err = pcall(function()
    vim.rpcrequest(child, "nvim_ui_attach", 112, 40, { rgb = true })
    vim.rpcrequest(child, "nvim_exec_lua", "assert(loadstring(...))()", { string.dump(check_grid) })
  end)
  vim.fn.jobstop(child)
  assert(ok, err)
end)

test("summary cache keys are scoped per conversation even when reply IDs repeat", function()
  vim.cmd("only")
  local view = dofile(root .. "annotate_view.lua")
  local cache_home = vim.fn.tempname()
  local state_home = vim.fn.tempname()
  local calls = 0
  local function fake_system(_cmd, _opts, on_exit)
    calls = calls + 1
    local idx = calls
    vim.schedule(function()
      on_exit({ code = 0, stdout = string.format('"Summary from run %d"\n', idx) })
    end)
    return { kill = function() end }
  end
  local ok, err = pcall(function()
    local target = { block_id = "b", summary = { cache_home = cache_home, system = fake_system, concurrency = 2 } }
    local p1 = view.pick_replies({
      { id = "step-2", timestamp = "2026-12-06T12:00:00Z", text = "First conversation reply" },
    }, target, { quit = function() end }, "Antigravity", "conv-first", state_home)
    vim.wait(200, function()
      return vim.api.nvim_buf_get_lines(p1.picker, 2, 3, false)[1]:find("Summary from run 1", 1, true) ~= nil
    end, 10)
    assert(vim.api.nvim_buf_get_lines(p1.picker, 2, 3, false)[1]:find("Summary from run 1", 1, true))
    eq(1, calls)
    vim.fn.feedkeys("q", "xt")

    -- Same reply ID ("step-2") in a different conversation must NOT reuse conv-first's cached summary.
    local p2 = view.pick_replies({
      { id = "step-2", timestamp = "2026-12-06T12:05:00Z", text = "Second conversation reply" },
    }, target, { quit = function() end }, "Antigravity", "conv-second", state_home)
    vim.wait(200, function()
      return vim.api.nvim_buf_get_lines(p2.picker, 2, 3, false)[1]:find("Summary from run 2", 1, true) ~= nil
    end, 10)
    local line2 = vim.api.nvim_buf_get_lines(p2.picker, 2, 3, false)[1]
    assert(line2:find("Summary from run 2", 1, true), "Expected fresh summary for second conversation, got: " .. line2)
    eq(2, calls)
    vim.fn.feedkeys("q", "xt")
  end)
  vim.fn.delete(cache_home, "rf")
  vim.fn.delete(state_home, "rf")
  assert(ok, err)
end)

test("copy_clipboard uses OSC52 for remote bookmarks and refuses remote pbcopy fallback", function()
  local orig_osc52 = package.loaded["vim.ui.clipboard.osc52"]
  local orig_preload = package.preload["vim.ui.clipboard.osc52"]
  local orig_system = vim.system
  local copied, pbcopy_called = nil, false
  package.loaded["vim.ui.clipboard.osc52"] = {
    copy = function()
      return function(lines) copied = table.concat(lines, "\n") end
    end,
  }
  vim.system = function(cmd, opts)
    if cmd and cmd[1] == "/usr/bin/pbcopy" then pbcopy_called = true end
    return orig_system(cmd, opts)
  end
  local ok, err = pcall(function()
    core.copy_clipboard({ clipboard = true, remote = true }, "line 1\nline 2")
    eq("line 1\nline 2", copied)
    eq(false, pbcopy_called)

    -- When OSC52 is unavailable on a remote host, fail closed rather than calling host pbcopy.
    package.loaded["vim.ui.clipboard.osc52"] = nil
    package.preload["vim.ui.clipboard.osc52"] = function() error("no osc52") end
    local copy_ok, copy_err = pcall(core.copy_clipboard, { clipboard = true, remote = true }, "secret")
    eq(false, copy_ok)
    assert(tostring(copy_err):find("unavailable", 1, true))
    eq(false, pbcopy_called)
  end)
  package.loaded["vim.ui.clipboard.osc52"] = orig_osc52
  package.preload["vim.ui.clipboard.osc52"] = orig_preload
  vim.system = orig_system
  assert(ok, err)
end)

test("direct dofile registers actions and defaults while Amber init defers until setup(opts)", function()
  local actions, bindings = {}, {}
  _G.rex = {
    action = function(spec) actions[spec.name] = spec end,
    bind = function(key, name) bindings[key] = name end,
    json = { encode = vim.json.encode, decode = vim.json.decode },
  }
  -- Direct dofile (existing Rex loaders / `rex do`) registers defaults immediately.
  dofile(root .. "annotate.lua")
  assert(actions.annotate_open)
  assert(actions.bookmarks_open)
  eq("annotate_open", bindings["ctrl+s>o"])
  eq("bookmarks_open", bindings["ctrl+s>b"])
  -- Amber module entrypoint defers registration until M.setup(opts) is called.
  actions, bindings = {}, {}
  local mod = dofile(root .. "../lua/rex-annotation/init.lua")
  eq(nil, actions.annotate_open)
  eq(nil, bindings["ctrl+s>o"])
  eq(false, (pcall(mod.setup, { keys = { reply = { send = "<CR>" } } }))) -- Enter is the key for comment.
  eq(false, (pcall(mod.setup, { keys = false })))
  eq(nil, actions.annotate_open)
  mod.setup({ key = "ctrl+h>r", bookmarks_key = false })
  assert(actions.annotate_open)
  assert(actions.bookmarks_open)
  eq("annotate_open", bindings["ctrl+h>r"])
  eq(nil, bindings["ctrl+s>o"])
  eq(nil, bindings["ctrl+s>b"])
  eq(nil, bindings["cmd+shift+b"])
  eq(nil, bindings["cmd+shift+[KeyB]"])
  _G.rex = nil
end)

test("the keys option checks its input and leaves the defaults alone", function()
  local keys = dofile(root .. "annotate_keys.lua")
  local defaults = keys.resolve()
  eq({ "<CR>" }, defaults.reply.comment)
  eq({ "q", "<Esc>" }, defaults.replies.close)
  local custom = keys.resolve({ reply = { comment = "c", general = false, send = { "<CR>", "<C-CR>" } } })
  eq({ "c" }, custom.reply.comment)
  eq({}, custom.reply.general)
  eq({ "<CR>", "<C-CR>" }, custom.reply.send)
  eq({ "m" }, custom.reply.manage)
  eq(defaults.replies, custom.replies)
  eq(custom, keys.resolve(vim.json.decode(vim.json.encode(custom)))) -- The view gets them as JSON.
  for _, case in ipairs({
    { { reply = { send = "<cr>" } }, "keys.reply.send uses <cr>, which is also the key for comment" },
    { { reply = { sent = "s" } }, "Unknown action keys.reply.sent" },
    { { repli = { send = "s" } }, "Unknown view keys.repli" },
    { { send = "s" }, "Unknown view keys.send" },
    { { reply = "s" }, "keys.reply must be a table" },
    { { editor = { save = "" } }, "keys.editor.save must be a key" },
    { { editor = { save = true } }, "keys.editor.save must be a key" },
    { { dialog = { discard = "<CR>" } }, "keys.dialog.discard must be one letter or digit" },
    { { dialog = { discard = false } }, "keys.dialog.discard must be one letter or digit" },
    { { dialog = { remove = "dd" } }, "keys.dialog.remove must be one key" },
    { { dialog = { remove = { "x", "<Esc>x" } } }, "keys.dialog.remove must be one key" },
    { "c", "keys must be a table" },
    { false, "keys must be a table" },
  }) do
    local ok, err = pcall(keys.resolve, case[1])
    eq(false, ok)
    assert(err:find(case[2], 1, true), err)
  end
  for _, key in ipairs({ "<CR>", "r", "ü", "<lt>" }) do
    eq({ key }, keys.resolve({ dialog = { remove = key } }).dialog.remove)
  end
  -- Two names for one key are found, two keys that look alike are allowed.
  for _, case in ipairs({
    { "<CR>", "<Enter>" }, { "<CR>", "<Return>" }, { "<CR>", "<C-m>" }, { "<CR>", "<c-M>" }, { "<Esc>", "<C-[>" },
    { "<Tab>", "<C-i>" }, { "<C-CR>", "<C-Enter>" }, { "<C-S-CR>", "<s-c-return>" }, { "<C-a>", "<C-A>" },
    { "<A-a>", "<M-a>" }, { "<M-S-a>", "<M-A>" }, { "<S-a>", "A" }, { "<lt>", "<" }, { "g<CR>", "g<Enter>" },
    { "<M-a>", "<M-A>", true }, { "<D-a>", "<D-A>", true }, { "x", "X", true }, { "<C-S-a>", "<C-a>", true },
    { "<S-CR>", "<CR>", true }, { "<M-CR>", "<CR>", true },
  }) do
    local ok = pcall(keys.resolve, { bookmark_editor = { save = case[1], newline = case[2] } })
    eq(case[3] or false, ok)
  end
  eq("Ctrl+Shift+Enter", keys.label("<c-s-cr>"))
  eq("Ctrl+Y/N", keys.name("reply", { "yes", "no" }))
  eq("q/Esc", keys.name("replies", "close"))
  eq("Press q or Esc", keys.press("replies", "close"))
end)

test("every key in every view follows the keys option, and so does the help", function()
  vim.cmd("only")
  -- Give each action a key of its own that no view uses by default.
  local custom, wanted, number = {}, {}, 0
  for view_name, actions in pairs(dofile(root .. "annotate_keys.lua").resolve()) do
    custom[view_name], wanted[view_name] = {}, {}
    for action in pairs(actions) do
      if view_name ~= "dialog" then
        number = number + 1
        custom[view_name][action] = "<F" .. (number % 60 + 1) .. ">"
        wanted[view_name][#wanted[view_name] + 1] = custom[view_name][action]
      end
    end
    table.sort(wanted[view_name])
  end
  local function check(name, without)
    local found = {}
    for _, mode in ipairs({ "n", "x", "i" }) do
      for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, mode)) do found[map.lhs] = true end
    end
    found = vim.tbl_keys(found)
    table.sort(found)
    eq(vim.tbl_filter(function(key) return key ~= (without and custom[name][without]) end, wanted[name]), found)
    local shown = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      vim.list_extend(shown, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false))
      vim.list_extend(shown, { vim.wo[win].winbar, vim.wo[win].statusline })
      local config = vim.api.nvim_win_get_config(win)
      for _, border in ipairs({ config.title or {}, config.footer or {} }) do
        for _, chunk in ipairs(border) do shown[#shown + 1] = chunk[1] end
      end
    end
    shown = table.concat(shown, "\n"):gsub("Esc then", "")
    for _, label in ipairs({ "Enter", "Esc", "Ctrl", "^Y", "^N", "Space", "PgUp" }) do
      assert(not shown:find(label, 1, true), name .. " still shows " .. label .. ":\n" .. shown)
    end
  end
  local function press(keys) vim.fn.feedkeys(vim.keycode(keys), "xt") end

  local view = dofile(root .. "annotate_view.lua")
  view.keys.use(custom)
  view.pick_replies({ { timestamp = "2026-12-06T13:00:00Z", text = "# One\ntwo" } }, { block_id = "b" },
    { quit = function() end }, "Codex")
  check("replies")
  press(custom.replies.open)
  check("reply")
  -- The editor starts in Insert mode; feedkeys leaves it, so look at its buffer.
  press(custom.reply.comment)
  check("editor")
  press("inote" .. custom.editor.save)
  press(custom.reply.preview)
  check("preview")
  press(custom.preview.back)
  press(custom.reply.manage)
  check("notes")
  press(custom.notes.back)
  press(custom.reply.list)
  check("replies")

  vim.cmd("only")
  local bookmarks = dofile(root .. "bookmarks_view.lua")
  bookmarks.keys.use(custom)
  bookmarks.open({ clipboard = false }, { list = function()
    return { { id = "b1", title = "First", body = "one", revision = 1 } }
  end }, { quit = function() end, messages = function() return { messages = {} } end })
  check("bookmarks")
  press(custom.bookmarks.open)
  check("bookmark")
  local input = vim.fn.input
  vim.fn.input = function() return "Title" end
  press(custom.bookmark.edit)
  vim.fn.input = input
  check("bookmark_editor")
  press(custom.bookmark_editor.cancel)
  check("bookmark")
  press(custom.bookmark.back)
  press(custom.bookmarks.show_messages)
  check("bookmarks")
  vim.cmd("only")
end)

test("custom keys act: c comments, Enter sends, Esc cancels a comment, and dialogs use their letters", function()
  vim.cmd("only")
  local view = dofile(root .. "annotate_view.lua")
  view.keys.use({ reply = { comment = "c", general = "C", send = { "<CR>", "<C-CR>" }, remove = "D" },
    editor = { cancel = { "q", "<Esc>" }, yes = "Y" }, dialog = { remove = "<CR>", discard = "x" } })
  local sent, asked = {}, {}
  local services = { send = function(payload) sent[#sent + 1] = payload end, quit = function() end }
  local function press(keys) vim.fn.feedkeys(vim.keycode(keys), "xt") end
  local confirm = vim.fn.confirm
  vim.fn.confirm = function(_, choices) asked[#asked + 1] = choices; return 2 end
  local session = view.open("one\ntwo\nthree", { block_id = "b" }, services, "Codex REPLY")
  local function comments() return vim.tbl_map(function(note) return note.comment end, session.draft.notes) end
  press("cline<CR>")
  press("jVjcY is typed, not a key<CR>")
  press("Cwhole<CR>")
  eq({ "line", "Y is typed, not a key", "whole" }, comments())
  eq("two\nthree", vim.trim(session.draft.notes[2].quote))
  press("cdropped<Esc><Esc>")
  eq({ "&Keep editing\n&x Discard" }, asked)
  press("ggDn") -- Any other key keeps the note.
  eq(3, #comments())
  press("ggD<CR>")
  eq({ "Y is typed, not a key", "whole" }, comments())
  eq(0, #sent)
  press("<CR>")
  eq(1, #sent)
  vim.fn.confirm = confirm
  vim.cmd("only")
end)

test("replies drawn ahead look like replies drawn on the spot, and reopen without old state", function()
  vim.cmd("only")
  local view = dofile(root .. "annotate_view.lua")
  local text = "# Title\n\n| a | long cell |\n| --- | --- |\n| 1 | " .. ("word "):rep(12) .. "|\n\n```lua\nlocal x = 1\n```\n- `code`"
  local names = {}
  for name, info in pairs(vim.api.nvim_get_all_options_info()) do
    if info.scope == "win" then names[#names + 1] = name end
  end
  local function look(win)
    local buf = vim.api.nvim_win_get_buf(win)
    local marks = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
      mark[1] = 0 -- IDs depend on how often a mark was drawn.
      marks[#marks + 1] = vim.inspect(mark)
    end
    table.sort(marks)
    local options = {}
    for _, name in ipairs(names) do options[name] = vim.wo[win][name] end
    return { lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false), marks = marks, options = options,
      cursor = vim.api.nvim_win_get_cursor(win), modifiable = vim.bo[buf].modifiable }
  end
  local function preview_of(picker)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_buf(win) ~= picker.picker then return win end
    end
  end
  for _, render in ipairs({ false, true }) do
    local looks = {}
    for _, wait in ipairs({ 30, 600 }) do -- Before drawing ahead starts, and after it is done.
      vim.cmd("only")
      local picker = view.pick_replies({ { id = "a", text = text }, { id = "b", text = "newest" } },
        { block_id = "b", render_markdown = render }, { quit = function() end }, "Pi")
      vim.wait(wait, function() return false end, 5)
      eq(2, #vim.api.nvim_list_wins()) -- No drawing window stays behind.
      vim.api.nvim_win_set_cursor(0, { 4, 0 })
      vim.cmd("doautocmd CursorMoved")
      vim.wait(30, function() return false end, 5)
      local seen = { preview = look(preview_of(picker)) }
      local session = picker.select(4)
      vim.wait(30, function() return false end, 5)
      seen.detail = look(0)
      vim.api.nvim_win_set_cursor(0, { 5, 2 })
      assert(session:close(false, true))
      vim.wait(wait, function() return false end, 5)
      session = picker.select(4)
      vim.wait(30, function() return false end, 5)
      eq({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
      seen.reopened = look(0)
      assert(session:close(false, true))
      looks[#looks + 1] = seen
      vim.cmd("only")
      vim.api.nvim_buf_delete(picker.picker, { force = true })
      vim.wait(30, function() return false end, 5)
    end
    eq(looks[1], looks[2])
  end
end)

test("saved bookmarks open without Python, equal its list, and leave anything unusual to it", function()
  local old_data_home, old_system = vim.env.XDG_DATA_HOME, vim.system
  local state = vim.fn.tempname()
  vim.fn.mkdir(state, "p")
  vim.env.XDG_DATA_HOME = state
  local path = state .. "/rex-annotation/bookmarks.json"
  local function store(value)
    local result = old_system({ "python3", root .. "../integrations/bookmark_store.py" },
      { stdin = vim.json.encode(value), text = true }):wait()
    return result.code == 0 and vim.json.decode(result.stdout) or nil
  end
  local ok, err = pcall(function()
    local bookmarks_view = dofile(root .. "bookmarks_view.lua")
    eq(nil, bookmarks_view.read_saved()) -- No file yet.
    local first = store({ op = "create", title = "First – ünï", body = "One\n\ttab" }).bookmark
    store({ op = "create", title = "Second", body = "Two" })
    store({ op = "update", id = first.id, title = "Third", body = "One", expected_revision = 1 })
    eq(store({ op = "list" }).bookmarks, bookmarks_view.read_saved())
    store({ op = "move", ids = { first.id }, direction = "down" })
    eq("Second", bookmarks_view.read_saved()[1].title)
    store({ op = "create", title = "New", body = "On top" })
    eq({ "New", "Second", "Third" }, vim.tbl_map(function(item) return item.title end, bookmarks_view.read_saved()))
    eq(store({ op = "list" }).bookmarks, bookmarks_view.read_saved())
    store({ op = "delete", id = store({ op = "list" }).bookmarks[1].id, expected_revision = 1 })
    store({ op = "move", ids = { first.id }, direction = "up" })

    vim.system = function() error("Python started") end
    vim.cmd("only")
    local panel = bookmarks_view.start({ clipboard = false }, {})
    local function titles() return table.concat(vim.api.nvim_buf_get_lines(panel.buffer, 2, -1, false), "\n") end
    assert(titles():find("Third.*Second"), titles())
    store({ op = "create", title = "Fourth", body = "Four" }) -- Another panel.
    panel.refresh()
    assert(titles():find("Fourth.*Third.*Second"), titles())
    vim.api.nvim_buf_delete(panel.buffer, { force = true })
    vim.system = old_system

    local good = table.concat(vim.fn.readfile(path), "\n")
    local function saved(text)
      vim.fn.writefile(vim.split(text, "\n", { plain = true }), path)
      vim.uv.fs_chmod(path, 384)
      return bookmarks_view.read_saved()
    end
    assert(saved(good))
    for _, change in ipairs({ { '"version": 1', '"version": 2' }, { '"revision": 1', '"revision": 0' },
      { '"revision": 1', '"revision": 1.5' }, { '"title": "Second"', '"title": " "' },
      { '"title": "Second"', '"title": "a\\tb"' }, { '"body": "Two"', '"body": "a\\u0007b"' },
      { '"body": "Two"', '"body": "Two", "extra": 1' }, { '"body": "Two"', '"body": null' },
      { '"updated_at": "', '"updated_at": "x' }, { '"id": "', '"id": "x' }, { "^{", "" },
      { '"order": %[', '"order": [1, ' }, { '"order": %[', '"order": ["a", "a", ' }, { '"order": %[', '"order": [["a"], ' } }) do
      local text, count = good:gsub(change[1], (change[2]:gsub("%%", "%%%%")), 1)
      eq(1, count)
      eq(nil, saved(text))
      eq(nil, store({ op = "list" })) -- Python refuses it too, and says why.
    end
    assert(saved(good))
    vim.uv.fs_chmod(path, 420) -- Python makes it private again.
    eq(nil, bookmarks_view.read_saved())
    store({ op = "list" })
    assert(bookmarks_view.read_saved())
    vim.uv.fs_rename(path, path .. ".real")
    vim.uv.fs_symlink(path .. ".real", path)
    eq(nil, bookmarks_view.read_saved())
  end)
  vim.system, vim.env.XDG_DATA_HOME = old_system, old_data_home
  vim.fn.delete(state, "rf")
  assert(ok, err)
end)

print("PASS " .. passed .. " Rex annotation tests")
