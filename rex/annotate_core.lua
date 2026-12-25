-- In-memory annotation model and Rex API boundary. No editor configuration or disk state.
local M = {}

local function text(value)
  assert(type(value) == "string" and value:find("%S"), "Text must not be blank")
  assert(not value:find("[%z\1-\8\11-\31\127]"), "Unsupported control character in text")
  return value
end

local function strip_local_file_links(value)
  return (value:gsub("%[([^%[%]]+)%]%(file://[^%s()]+%)", "%1"))
end

function M.draft(source, heading, strip_file_urls)
  local draft = { source = source, notes = {}, next_id = 0, dirty = false }
  function draft:add(quote, comment, range)
    text(quote)
    text(comment)
    self.next_id = self.next_id + 1
    table.insert(self.notes, { id = self.next_id, quote = quote, comment = comment, range = range })
    self.dirty = true
    return self.next_id
  end
  function draft:add_general(comment)
    text(comment)
    self.next_id = self.next_id + 1
    table.insert(self.notes, { id = self.next_id, quote = nil, comment = comment, range = nil, general = true })
    self.dirty = true
    return self.next_id
  end
  function draft:edit(id, comment)
    text(comment)
    for _, note in ipairs(self.notes) do
      if note.id == id then note.comment = comment; self.dirty = true; return end
    end
    error("Annotation no longer exists")
  end
  function draft:remove(id)
    for i, note in ipairs(self.notes) do
      if note.id == id then table.remove(self.notes, i); self.dirty = #self.notes > 0; return end
    end
    error("Annotation no longer exists")
  end
  function draft:format(without_heading)
    if #self.notes == 0 then return "" end
    local parts = {}
    if not without_heading then
      local title = heading == nil and "# Terminal annotations" or heading
      if type(title) == "string" and title ~= "" then
        parts[1] = title
      end
    end
    local generals = {}
    for _, note in ipairs(self.notes) do
      if note.general or not note.quote then
        generals[#generals + 1] = note.comment
      else
        -- Linewise selection includes the following separator. Omit just that
        -- newline in the payload, not blank lines inside the quoted text.
        local quote = note.range and note.range.mode == "V" and note.quote:gsub("\n$", "") or note.quote
        if strip_file_urls then
          quote = strip_local_file_links(quote)
        end
        local feedback = "Feedback: " .. note.comment
        if note.comment:find("\n", 1, true) then
          -- Preserve literal multiline feedback without letting its Markdown
          -- consume the next annotation. Use a fence longer than any tilde run.
          local length = 3
          for run in note.comment:gmatch("~+") do length = math.max(length, #run + 1) end
          local fence = string.rep("~", length)
          feedback = "Feedback:\n\n" .. fence .. "\n" .. note.comment .. "\n" .. fence
        end
        parts[#parts + 1] = "> " .. quote:gsub("\n", "\n> ") .. "\n\n" .. feedback
      end
    end
    for _, comment in ipairs(generals) do
      parts[#parts + 1] = comment
    end
    return table.concat(parts, "\n\n")
  end
  return draft
end

function M.reply_drafts(block_id, reply_count, heading, strip_file_urls)
  local strip = strip_file_urls ~= false
  local drafts = {}
  return {
    for_reply = function(index)
      if not drafts[index] then drafts[index] = M.draft(block_id, false, strip) end
      return drafts[index]
    end,
    count = function(index)
      if index then return drafts[index] and #drafts[index].notes or 0 end
      local count = 0
      for _, draft in pairs(drafts) do count = count + #draft.notes end
      return count
    end,
    entries = function()
      local result = {}
      for index = 1, reply_count do
        local owner = drafts[index]
        if owner then
          for _, note in ipairs(owner.notes) do
            result[#result + 1] = { reply = index, owner = owner, note = note }
          end
        end
      end
      return result
    end,
    dirty = function()
      for _, draft in pairs(drafts) do if draft.dirty then return true end end
      return false
    end,
    mark_clean = function()
      for _, draft in pairs(drafts) do draft.dirty = false end
    end,
    format = function()
      local sections, only = {}, nil
      for index = 1, reply_count do
        local draft = drafts[index]
        if draft and #draft.notes > 0 then
          only = draft
          sections[#sections + 1] = "## Reply " .. index .. "\n\n" .. draft:format(true)
        end
      end
      if #sections == 0 then return "" end
      if #sections == 1 then
        local body = only:format(true)
        if type(heading) == "string" and heading ~= "" then
          return heading .. "\n\n" .. body
        end
        return body
      end
      local multi_heading = heading == nil and "Feedback on your previous replies:" or heading
      if type(multi_heading) == "string" and multi_heading ~= "" then
        return multi_heading .. "\n\n" .. table.concat(sections, "\n\n")
      end
      return table.concat(sections, "\n\n")
    end,
  }
end

local function source_pane(view, target)
  local function find(node)
    if type(node) ~= "table" then return nil end
    if node.block_id == target.block_id then return node.rect end
    if node.split then return find(node.split.before) or find(node.split.after) end
  end
  for _, window in ipairs(view.windows or {}) do
    if window.window_id == target.window_id then
      for _, layer in ipairs(window.layers or {}) do
        local rect = layer.state ~= "minimized" and find(layer.layout)
        if rect then
          -- Rex retains unzoomed layout rects while the zoomed block fills the window.
          if window.zoomed_block_id == target.block_id then rect = { 0, 0, 1, 1 } end
          return window, rect
        end
      end
    end
  end
end

function M.overlay_bounds(view, target, bounds_opt)
  local _, rect = source_pane(view, target)
  assert(rect and #rect == 4, "Source pane geometry is unavailable; focus the target and retry")
  for _, value in ipairs(rect) do assert(type(value) == "number", "Invalid source pane geometry") end
  assert(rect[3] > 0 and rect[4] > 0, "Source pane has no visible area")
  if type(bounds_opt) == "table" and #bounds_opt == 4 then
    return bounds_opt
  end
  -- Use the Rex window dimensions (not the source split's) for a comfortable reading column and height.
  local width = type(bounds_opt) == "table" and type(bounds_opt.width) == "number" and bounds_opt.width or 0.5
  local height = type(bounds_opt) == "table" and type(bounds_opt.height) == "number" and bounds_opt.height or 0.7
  return { (1 - width) / 2, (1 - height) / 2, width, height }
end

function M.restore_focus(call, target, overlay_block)
  if not overlay_block or not target.window_id then return false end
  local view = call("session.view", { session_id = target.session_id })
  local window = source_pane(view, target)
  if not window then return false end
  local active = window
  if target.separate_tab then
    active = nil
    for _, candidate in ipairs(view.windows or {}) do
      if candidate.window_id == view.active_window_id then active = candidate; break end
    end
  end
  if not active or view.active_window_id ~= active.window_id
    or active.focused_block_id ~= overlay_block then return false end
  -- Do this BEFORE the overlay process exits: automatic close chooses another
  -- tiled pane, not necessarily the pane from which annotation was requested.
  call("session.focus_block", { session_id = target.session_id, block_id = target.block_id })
  return true
end

-- Hide the floating layer that holds only overlay_block. Returns whether it is hidden. Its process keeps running.
function M.minimize(call, target, overlay_block)
  if target.separate_tab then return false end
  local view = call("session.view", { session_id = target.session_id })
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      local blocks = layer.blocks or {}
      local first = type(blocks[1]) == "table" and blocks[1].block_id or blocks[1]
      if layer.kind == "floating" and #blocks == 1 and first == overlay_block then
        call("session.set_layer_state", { session_id = target.session_id, layer_id = layer.layer_id, state = "minimized" })
        return true
      end
    end
  end
  return false
end

-- `call` is the Rex API system boundary, not a terminal-output scraper.
function M.capture(call, target, limit)
  limit = limit or 4 * 1024 * 1024
  local started = os.time()
  local function read(method, args)
    assert(os.time() - started < 15, "Capture exceeded 15 seconds; retry with less output")
    return call("com.superlogical.terminal." .. method, {
      session_id = target.session_id, block_id = target.block_id, args = args,
    })
  end
  local first = read("format", { format = "text", trim = false, unwrap = true, max_bytes = 262144 })
  local content = first.content
  assert(type(content) == "string", "Rex returned no snapshot")
  assert(#content <= limit and (not first.total or first.total <= limit), "Snapshot exceeds 4 MiB; use a smaller source")
  if not first.id then
    assert(first.eof ~= false and (not first.total or first.total == #content), "Incomplete snapshot")
    return content
  end
  assert(first.id > 0, "Rex returned an unsafe snapshot reference")
  for _ = 1, 128 do
    local part = read("blob_read", { id = first.id, offset = #content, max_bytes = 262144 })
    assert(part.id == first.id and type(part.data) == "string", "Snapshot reference changed")
    assert(#part.data > 0 or part.eof, "Snapshot pagination made no progress")
    content = content .. part.data
    assert(#content <= limit, "Snapshot exceeds 4 MiB; use a smaller source")
    if part.eof then
      assert(not part.total or part.total == #content, "Incomplete snapshot")
      return content
    end
  end
  error("Snapshot pagination exceeded its limit")
end

local function clean_executable_name(value)
  if type(value) ~= "string" or value == "" then return "" end
  local base = value:match("([^/]+)$") or value
  base = base:gsub("^%-", "")
  base = base:gsub("%s*%(deleted%)$", "")
  base = base:gsub("%.%d+%.old$", "")
  return base
end

function M.identity(process)
  if process.last_exit and process.last_exit ~= vim.NIL then return nil end
  local p = process.foreground
  if type(p) ~= "table" or type(p.pid) ~= "number" then return nil end
  local path, script, argv0 = p.path or "", p.script or "", p.argv0 or ""
  local cleaned_path = path:gsub("%s*%(deleted%)$", "")
  local base = clean_executable_name(cleaned_path)
  local argv0_base = clean_executable_name(argv0)
  local name_base = clean_executable_name(p.name)
  local fallback_base = path == "" and (argv0_base ~= "" and argv0_base or name_base) or ""
  local agent
  if base == "codex" or fallback_base == "codex" then
    agent = "Codex"
  elseif base == "claude" or base == "cux" or cleaned_path:match("/claude/versions/[%d.]+$")
      or fallback_base == "claude" or fallback_base == "cux" then
    agent = "Claude Code"
  elseif base == "agy" or base == "antigravity"
      or argv0_base == "agy" or argv0_base == "antigravity"
      or fallback_base == "agy" or fallback_base == "antigravity" then
    agent = "Antigravity"
  elseif base == "opencode" or argv0_base == "opencode" or fallback_base == "opencode" then
    agent = "OpenCode"
  elseif base:match("^node") and (argv0 == "pi" or script:match("/pi%-coding%-agent/dist/.*cli%.js$")) then
    agent = "Pi"
  end
  if not agent then return nil end
  -- cwd only labels the target pane; process comparison ignores it.
  return { agent = agent, pid = p.pid, path = path, script = script, argv0 = argv0,
    cwd = type(p.cwd) == "string" and p.cwd or nil }
end

function M.same_process(left, right)
  return left and right and left.agent == right.agent and left.pid == right.pid
    and left.path == right.path and left.script == right.script and left.argv0 == right.argv0
end
local same_process = M.same_process

local function check_process(call, target, original, message)
  local args = { session_id = target.session_id, block_id = target.block_id, args = vim.empty_dict() }
  local current = M.identity(call("com.superlogical.terminal.process", args))
  assert(same_process(current, original), message or "Destination process changed; copy instead")
  return current, args
end

-- The steps of a delivery. Each makes several Rex calls, and gives focus back to the source pane
-- when it is the last one: `overlay` is the block ID of this view. They run in Neovim, or inside
-- one `rex do` process, where `vim` has only empty_dict (see M.run_step). `call` is the same in both.
M.steps = {}

-- Returns "sent", or "pasted" when Enter must follow.
function M.steps.paste(call, target, original, payload, submit, overlay)
  local _, args = check_process(call, target, original)
  -- Require bracketed paste (mode 2004) before both atomic and legacy sends:
  -- Rex's terminal.input paste part converts newlines to carriage returns when
  -- mode 2004 is off, which would split a multiline annotation across submits.
  local modes = call("com.superlogical.terminal.modes", args)
  local bracketed = false
  for _, mode in ipairs(modes.modes or {}) do
    if mode.number == 2004 and not mode.ansi and mode.set == true then bracketed = true end
  end
  assert(bracketed, "Destination does not enable bracketed paste; copy instead")
  if submit then
    -- Atomic paste + Enter via com.superlogical.terminal.input (Rex >= 1.0.2-preview.1)
    -- prevents other input or state drift between paste and submit.
    local input_ok, input_result = pcall(call, "com.superlogical.terminal.input", {
      session_id = target.session_id,
      block_id = target.block_id,
      args = {
        parts = {
          { paste = payload },
          { key = "enter" },
        },
      },
    })
    if input_ok then
      return M.steps.leave(call, target, overlay)
    end
    local input_err = tostring(input_result)
    if not (input_err:find("method not found", 1, true) and input_err:find('"input"', 1, true)) then
      error(input_result, 0)
    end
    -- Older Rex servers without com.superlogical.terminal.input fall back to
    -- bracketed paste + post-paste revalidation + Enter via block.event.
  end
  -- Never retry this side effect: a timeout can mean the paste already happened.
  call("block.event", { session_id = target.session_id, block_id = target.block_id,
    event = { type = "paste", payload = { text = payload } } })
  return "pasted", not submit and M.steps.focus(call, target, overlay)
end

-- What runs in the pane now.
function M.steps.process(call, target)
  return call("com.superlogical.terminal.process",
    { session_id = target.session_id, block_id = target.block_id, args = vim.empty_dict() })
end

function M.steps.enter(call, target, original, overlay)
  check_process(call, target, original,
    "Destination process changed after paste; message was not submitted. Inspect the draft before retrying")
  local ok, result = pcall(call, "block.event", { session_id = target.session_id, block_id = target.block_id,
    event = { type = "key", payload = { key = "enter" } } })
  assert(ok, "Paste was sent but Enter failed; inspect the draft before retrying. " .. tostring(result))
  return M.steps.leave(call, target, overlay)
end

-- Whether focus needs no more work. The delivery is done by now, so a failure here is not its failure.
function M.steps.focus(call, target, overlay)
  return type(overlay) == "string" and pcall(M.restore_focus, call, target, overlay)
end

-- After a message was submitted: give focus back, then hide this view. It closes a moment later.
-- Returns "sent", whether focus needs no more work, and whether the view is hidden.
function M.steps.leave(call, target, overlay)
  local focused = M.steps.focus(call, target, overlay)
  if type(overlay) ~= "string" then return "sent", focused, false end
  local asked, hidden = pcall(M.minimize, call, target, overlay) -- The message is sent; a failure here is not its failure.
  return "sent", focused, asked and hidden
end

local function in_neovim(call)
  return function(step, ...) return M.steps[step](call, ...) end
end

-- Check the conversation right before the paste. A changed process explains a failed check better.
local function validated(call, target, original, validate_session)
  if not validate_session then return end
  local ok, err = pcall(validate_session)
  if ok then return end
  local asked, process = pcall(call, "com.superlogical.terminal.process",
    { session_id = target.session_id, block_id = target.block_id, args = vim.empty_dict() })
  assert(not asked or same_process(M.identity(process), original), "Destination process changed; copy instead")
  error(err, 0)
end

-- run: how to run a step, such as M.run_step. overlay: see M.steps. Returns whether focus is back.
-- M.send also returns whether the view is hidden; after a Pi send, the caller still has to leave.
function M.insert(call, target, original, payload, pi_insert, validate_session, run, overlay)
  text(payload)
  assert(original, "No recognized agent was captured; copy instead")
  if pi_insert then
    local current = check_process(call, target, original)
    assert(current.agent == "Pi", "Editor bridge is only supported for Pi")
    pi_insert(payload) -- Exact text through Pi's editor API, independent of Vim mode.
    return false
  end
  validated(call, target, original, validate_session)
  local _, focused = (run or in_neovim(call))("paste", target, original, payload, false, overlay)
  return focused
end

function M.send(call, target, original, payload, pi_send, validate_session, run, overlay)
  text(payload)
  assert(original, "No recognized agent was captured; copy instead")
  if pi_send then
    local current = check_process(call, target, original)
    assert(current.agent == "Pi", "Editor bridge is only supported for Pi")
    pi_send(payload)
    return false
  end
  run = run or in_neovim(call)
  validated(call, target, original, validate_session)
  local state, focused, hidden = run("paste", target, original, payload, true, overlay)
  if state == "sent" then return focused, hidden end
  if validate_session then
    local valid, failure = pcall(validate_session)
    assert(valid, "Session changed after paste; message was not submitted. Inspect the draft before retrying. " .. tostring(failure))
  end
  local ok, entered, done, left = pcall(run, "enter", target, original, overlay)
  if not ok then
    if not tostring(entered):find("nspect the draft", 1, true) then
      entered = "Paste was sent but Enter failed; inspect the draft before retrying. " .. tostring(entered)
    end
    error(entered, 0)
  end
  return done, left
end

-- Every `rex` process takes about 20 ms to start, however little it does. So run all calls of a
-- step in one. Its result says whether the step ran; without one, it may or may not have pasted.
local STEP_SCRIPT = [[
vim = { empty_dict = function() return {} end }
local request = rex.args
local loaded, core = pcall(dofile, request.core)
if not loaded then return { unavailable = tostring(core) } end
local function call(method, args)
  local result, err = rex.call(method, args)
  if not result then error(err or (method .. " failed"), 0) end
  return result
end
local arguments = request.arguments
local ok, state, focused, hidden = pcall(core.steps[request.step], call, unpack(arguments, 1, request.count))
if not ok then return { ok = false, error = tostring(state) } end
return { ok = true, state = state, focused = focused == true, hidden = hidden == true }
]]

local function step_command(session)
  return { "rex", "--timeout", "5s", "do", "-s", session, "-e", STEP_SCRIPT, "--args", "-", "--json" }
end

local function plugin_root()
  local source = debug.getinfo(1, "S").source:gsub("^@", "")
  return assert(source:match("^(.*[/\\])"), "Missing plugin directory") .. "../"
end

-- Processes started before they are needed, so that Ctrl+Enter does not wait for them to start.
-- A waiting step has not connected to Rex and does nothing until it gets its arguments; without
-- them it ends. The checker looks nothing up until it is asked. All end when this Neovim does.
local ready = { steps = {} }

-- session: the Rex session. steps: how many Rex steps to keep ready. checks: whether to keep an
-- agent checker ready too. Later calls replace only what was used.
function M.get_ready(session, steps, checks)
  ready.plan = { session, steps, checks }
  while #ready.steps < steps do
    local ok, process = pcall(vim.system, step_command(session), { stdin = true, text = true })
    if not ok then break end
    table.insert(ready.steps, { process = process, session = session })
  end
  if not checks or (ready.checker and not ready.checker.closed) then return end
  local checker = { session = session, chunks = {} }
  local ok, process = pcall(vim.system, { "python3", plugin_root() .. "integrations/run_session_replies.py", "serve",
    "--session", session }, { stdin = true, text = true, stdout = function(_, chunk)
      if not chunk then checker.closed = true; return end
      checker.chunks[#checker.chunks + 1] = chunk
      if chunk:sub(-1) == "\n" then checker.answered = true end
    end }, function() checker.closed = true end)
  if ok then
    checker.process = process
    ready.checker = checker
  end
end

function M.step_is_ready(session)
  local first = ready.steps[1]
  return first ~= nil and first.session == session and not first.process:is_closing()
end

-- A view that is still open after a step, such as a failed delivery, may need more.
local function get_ready_later()
  if ready.plan and not ready.waiting then
    ready.waiting = true
    vim.defer_fn(function() ready.waiting = false; M.get_ready(unpack(ready.plan)) end, 500)
  end
end

local function start_step(session, input)
  while #ready.steps > 0 do
    local waiting = table.remove(ready.steps, 1)
    get_ready_later()
    if waiting.session == session and not waiting.process:is_closing() then
      waiting.process:write(input) -- It runs only once it has all of this, so nothing is sent twice.
      waiting.process:write(nil)
      return waiting.process
    end
  end
  return vim.system(step_command(session), { stdin = input, text = true })
end

function M.run_step(call, step, target, ...)
  local source = debug.getinfo(1, "S").source:gsub("^@", "")
  local arguments = { { session_id = target.session_id, block_id = target.block_id, window_id = target.window_id,
    separate_tab = target.separate_tab }, ... }
  local count = select("#", ...) + 1
  for index = 1, count do if arguments[index] == nil then arguments[index] = vim.NIL end end
  local result = start_step(target.session_id, vim.json.encode({ core = vim.fn.fnamemodify(source, ":p"), step = step,
    arguments = arguments, count = count })):wait(40000) -- Above the 5 s limits of all calls in a step together.
  local decoded, answer = pcall(vim.json.decode, result.stdout or "")
  if result.code == 0 and decoded and type(answer) == "table" then
    if answer.ok == true then return answer.state, answer.focused, answer.hidden end
    if answer.ok == false then error(answer.error, 0) end
  end
  -- Only a step that certainly did not start may run again.
  if (result.code == 0 and decoded and type(answer) == "table" and answer.unavailable)
    or (result.code ~= 0 and (result.stderr or ""):find('unknown command "do"', 1, true)) then
    return M.steps[step](call, target, ...)
  end
  error("Rex request failed or timed out; draft kept. " .. ((step == "paste" or step == "enter")
    and "The message may already be in the agent, so check its pane before you send again. " or "")
    .. (result.stderr or ""), 0)
end

-- One local request per action. Socket inode contains no transcript or handoff payload.
function M.pi_request(target, pid, request)
  local uv = vim.uv or vim.loop
  local root = "/tmp/rex-annotate-pi-" .. uv.getuid()
  for _, item in ipairs({ { root, "directory" }, { root .. "/" .. pid .. ".sock", "socket" } }) do
    local stat = uv.fs_lstat(item[1])
    assert(stat and stat.type == item[2] and stat.uid == uv.getuid() and bit.band(stat.mode, 63) == 0,
      "Pi annotation bridge unavailable. Install rex-annotation in Pi; reload that Pi only when it is safe to clear session-only auth.")
  end
  local pipe = uv.new_pipe(false)
  local done, failure = false, nil
  local chunks, size = {}, 0
  local function finish(err)
    if done then return end
    failure, done = err, true
    if not pipe:is_closing() then pipe:close() end
  end
  pipe:connect(root .. "/" .. pid .. ".sock", function(err)
    if err then finish(err); return end
    pipe:read_start(function(read_error, chunk)
      if read_error then finish(read_error); return end
      if not chunk then finish(); return end
      size = size + #chunk
      if size > 12 * 1024 * 1024 then finish("Pi bridge response is too large"); return end
      chunks[#chunks + 1] = chunk
    end)
    pipe:write(vim.json.encode({ version = 1, pid = pid, session = target.session_id,
      block = target.block_id, op = request.op, sessionId = request.sessionId, text = request.text }) .. "\n",
      function(write_error) if write_error then finish(write_error) end end)
  end)
  if not vim.wait(3000, function() return done end, 10) then finish("Pi bridge timed out; inspect the original draft before retrying") end
  assert(not failure, failure)
  local response = vim.json.decode(table.concat(chunks))
  assert(type(response) == "table", "Invalid Pi bridge response")
  assert(response.ok == true, response.error or "Pi annotation request failed")
  assert(response.pid == pid and type(response.sessionId) == "string", "Pi bridge identity changed")
  return response
end

-- Send a request to the checker that is ready. Return nil if there is none, or a function that
-- waits for the result, which is nil if the checker ended without an answer.
local function ask_checker(session, arguments)
  local checker = ready.checker
  if not checker or checker.closed or checker.session ~= session or (checker.asked and not checker.answered) then
    return nil
  end
  checker.asked, checker.answered, checker.chunks = true, false, {}
  local chunks = checker.chunks
  if not pcall(checker.process.write, checker.process, vim.json.encode(arguments) .. "\n") then return nil end
  return function()
    vim.wait(20000, function() return checker.chunks ~= chunks or checker.answered or checker.closed end, 5)
    local status, output = table.concat(chunks):match("^(%d+) (.*)\n$")
    if status then
      status = tonumber(status)
      return { code = status, stdout = status == 0 and output or "", stderr = status ~= 0 and vim.json.decode(output) or "" }
    end
    get_ready_later()
    if checker.closed then return nil end
    checker.closed = true -- Too slow: never read a late answer as the next one.
    checker.process:kill(9)
    return { code = 124 }
  end
end

-- Native Codex/Claude/Antigravity/OpenCode adapters read only an explicitly registered or PID-verified transcript.
-- Start a request. The returned function waits for the response, or raises its error.
function M.start_agent_request(target, original, request)
  local agents = { Codex = "codex", ["Claude Code"] = "claude", Antigravity = "agy", OpenCode = "opencode" }
  local agent = original and agents[original.agent]
  assert(agent, "No supported native transcript adapter")
  assert(request.op == "replies" or request.op == "messages" or request.op == "validate",
    "Unsupported agent annotation request")
  local root = plugin_root()
  local command = { "python3", root .. "integrations/run_session_replies.py", request.op,
    "--agent", agent, "--pid", tostring(original.pid), "--session", target.session_id, "--block", target.block_id }
  if request.op == "replies" then
    command[#command + 1] = "--include-prompts"
  end
  if request.sessionId then
    command[#command + 1] = "--conversation"
    command[#command + 1] = request.sessionId
  end
  -- The adapter bounds each check itself; the limit covers a busy machine running several of them.
  local wait = ask_checker(target.session_id, vim.list_slice(command, 3))
  local process = not wait and vim.system(command, { text = true, timeout = 20000 })
  return function()
    local result = wait and wait()
    if not result then -- The checker ended. It only reads, so ask again.
      process = process or vim.system(command, { text = true, timeout = 20000 })
      result = process:wait()
    end
    assert(result.code ~= 124, "Agent session check timed out; notes kept. Try again.")
    assert(result.code == 0, "Agent session unavailable; notes kept. " .. (result.stderr or result.stdout or ""))
    assert(#(result.stdout or "") <= 12 * 1024 * 1024, "Agent reply response is too large")
    local response = vim.json.decode(result.stdout)
    assert(type(response) == "table" and type(response.sessionId) == "string", "Invalid agent session response")
    assert(not request.sessionId or response.sessionId == request.sessionId, "Agent conversation changed; open a new annotation pane")
    return response
  end
end

function M.agent_request(target, original, request)
  return M.start_agent_request(target, original, request)()
end

local function parse_timestamp(value)
  if type(value) ~= "string" then return nil end
  local year, month, day, hour, minute, second, suffix = value:match(
    "^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
  if not year then return nil end
  year, month, day = tonumber(year), tonumber(month), tonumber(day)
  hour, minute, second = tonumber(hour), tonumber(minute), tonumber(second)
  local zone = suffix
  if zone:sub(1, 1) == "." then zone = zone:match("^%.[0-9]+(.*)$") or "" end
  local offset = 0
  if zone ~= "Z" and zone ~= "z" then
    local sign, offset_hour, offset_minute = zone:match("^([+-])(%d%d):?(%d%d)$")
    if not sign then return nil end
    offset_hour, offset_minute = tonumber(offset_hour), tonumber(offset_minute)
    if offset_hour > 14 or offset_minute > 59 or (offset_hour == 14 and offset_minute ~= 0) then return nil end
    offset = (offset_hour * 60 + offset_minute) * (sign == "+" and 1 or -1)
  end
  local month_days = { 31, (year % 4 == 0 and (year % 100 ~= 0 or year % 400 == 0)) and 29 or 28,
    31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
  if year < 1 or month < 1 or month > 12 or day < 1 or day > month_days[month]
    or hour > 23 or minute > 59 or second > 59 then return nil end
  local adjusted_year = year - (month <= 2 and 1 or 0)
  local era = math.floor(adjusted_year / 400)
  local year_of_era = adjusted_year - era * 400
  local month_index = month + (month > 2 and -3 or 9)
  local day_of_year = math.floor((153 * month_index + 2) / 5) + day - 1
  local day_of_era = year_of_era * 365 + math.floor(year_of_era / 4) - math.floor(year_of_era / 100) + day_of_year
  return (era * 146097 + day_of_era - 719468) * 86400 + hour * 3600 + minute * 60 + second - offset * 60
end

-- Shared by the reply picker and the bookmarks message list.
function M.relative_time(timestamp)
  local instant = parse_timestamp(timestamp)
  if not instant then return "?" end
  local delta = instant - os.time()
  local future = delta > 0
  local seconds = math.abs(delta)
  if seconds < 60 then return future and "+<1m" or "now" end
  local amount, unit
  if seconds < 3600 then amount, unit = math.floor(seconds / 60), "m"
  elseif seconds < 86400 then amount, unit = math.floor(seconds / 3600), "h"
  elseif seconds < 30 * 86400 then amount, unit = math.floor(seconds / 86400), "d"
  elseif seconds < 365 * 86400 then amount, unit = math.floor(seconds / (30 * 86400)), "mo"
  else amount, unit = math.floor(seconds / (365 * 86400)), "y" end
  local label = tostring(math.max(1, amount)) .. unit
  return future and ("+" .. label) or label
end

function M.copy_clipboard(target, payload, opts)
  opts = opts or {}
  assert(target and target.clipboard ~= false,
    opts.unavailable_message or "Clipboard copy is unavailable on this client")
  local ok, osc52 = pcall(require, "vim.ui.clipboard.osc52")
  if ok and type(osc52) == "table" and type(osc52.copy) == "function" then
    osc52.copy("+")(vim.split(payload, "\n", { plain = true }))
    return
  end
  if not target.remote and vim.fn.executable("/usr/bin/pbcopy") == 1 then
    local result = vim.system({ "/usr/bin/pbcopy" }, { stdin = payload, timeout = 3000 }):wait()
    assert(result.code == 0, opts.fail_message or "Clipboard failed")
    return
  end
  error("Clipboard copy is unavailable on this host")
end

return M
