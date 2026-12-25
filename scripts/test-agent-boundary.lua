-- Synthetic delivery boundary regression; never connects to Rex or an agent.
local core = dofile("rex/annotate_core.lua")
local process = { foreground = { pid = 42, path = "/bin/codex" } }
local original = core.identity(process)
local target = { session_id = "owned-session", block_id = "owned-block" }
local events = {}
local input_calls = {}
local function call(method, args)
  if method == "com.superlogical.terminal.process" then return process end
  if method == "com.superlogical.terminal.input" then
    error('method not found: "input" (status=404)', 0)
  end
  if method == "com.superlogical.terminal.modes" then return { modes = { { number = 2004, set = true } } } end
  assert(method == "block.event")
  events[#events + 1] = args.event
  return {}
end
local function atomic_call(method, args)
  if method == "com.superlogical.terminal.process" then return process end
  if method == "com.superlogical.terminal.modes" then return { modes = { { number = 2004, set = true } } } end
  assert(method == "com.superlogical.terminal.input")
  input_calls[#input_calls + 1] = args
  return {}
end
local validations = 0
core.insert(call, target, original, "payload", nil, function() validations = validations + 1 end)
assert(validations == 1 and #events == 1 and events[1].type == "paste")
events = {}
local ok = pcall(core.insert, call, target, original, "payload", nil, function() error("stale conversation") end)
assert(not ok and #events == 0)
-- Atomic terminal.input path validates before submitting and refuses delivery on failure.
local atomic_ok = pcall(core.send, atomic_call, target, original, "payload", nil, function() error("stale conversation") end)
assert(not atomic_ok and #input_calls == 0)
validations = 0
core.send(atomic_call, target, original, "payload", nil, function() validations = validations + 1 end)
assert(validations == 1 and #input_calls == 1 and input_calls[1].args.parts[1].paste == "payload" and input_calls[1].args.parts[2].key == "enter")
-- Non-"method not found" errors (such as a timeout) from terminal.input must re-raise without falling back.
local fallback_events = 0
local timeout_ok, timeout_err = pcall(core.send, function(method)
  if method == "com.superlogical.terminal.process" then return process end
  if method == "com.superlogical.terminal.modes" then return { modes = { { number = 2004, set = true } } } end
  if method == "com.superlogical.terminal.input" then error("Rex request timed out", 0) end
  fallback_events = fallback_events + 1
  return {}
end, target, original, "payload", nil, function() end)
assert(not timeout_ok and tostring(timeout_err):find("timed out", 1, true) and fallback_events == 0)
-- Legacy block.event fallback (on servers without terminal.input) revalidates before paste and before Enter.
validations = 0
local sent, err = pcall(core.send, call, target, original, "payload", nil, function()
  validations = validations + 1
  if validations == 2 then error("new conversation") end
end)
assert(not sent and tostring(err):find("Inspect the draft", 1, true))
assert(#events == 1 and events[1].type == "paste")
events = {}
core.send(call, target, original, "payload", nil, function() end)
assert(#events == 2 and events[1].type == "paste" and events[2].type == "key" and events[2].payload.key == "enter")
print("PASS delivery revalidates the exact conversation before paste and again before Send")
local system = vim.system
local observed
vim.system = function(command, options)
  observed = command
  assert(options.timeout == 20000)
  return { wait = function() return { code = 0, stdout = '{"sessionId":"conversation","replies":[]}' } end }
end
local response = core.agent_request(target, original, { op = "validate", sessionId = "conversation" })
vim.system = system
assert(response.sessionId == "conversation")
assert(observed[1] == "python3" and observed[2]:find("integrations/run_session_replies.py", 1, true))
assert(observed[3] == "validate" and observed[5] == "codex")
assert(observed[#observed] == "conversation")
print("PASS native-session adapter uses explicit argv and the saved conversation identity")
vim.system = function() return { wait = function() return { code = 124, stdout = "", stderr = "" } end } end
local finished, slow = pcall(core.agent_request, target, original, { op = "replies" })
vim.system = system
assert(not finished and tostring(slow):find("timed out; notes kept", 1, true), tostring(slow))
print("PASS a native-session check that times out says so")
vim.system = function(command)
  observed = command
  return { wait = function() return { code = 0, stdout = '{"sessionId":"conversation","messages":[],"truncated":false}' } end }
end
response = core.agent_request(target, original, { op = "messages" })
vim.system = system
assert(response.messages and observed[3] == "messages", vim.inspect(observed))
assert(not vim.tbl_contains(observed, "--include-prompts") and not vim.tbl_contains(observed, "--conversation"))
local placed = core.identity({ foreground = { pid = 7, path = "/bin/codex", cwd = "/work/project" } })
assert(placed.cwd == "/work/project", vim.inspect(placed))
print("PASS the messages request reads the pane's typed messages and the identity keeps its folder")

-- One `rex do` process runs a whole delivery step. fake_rex runs the script it is given, as Rex does.
local function fake_rex(call, log)
  return function(command, options)
    assert(command[1] == "rex" and command[4] == "do" and command[6] == target.session_id, vim.inspect(command))
    local request = vim.json.decode(options.stdin, { luanil = { object = true, array = true } })
    log[#log + 1] = request.step
    local env = { dofile = dofile, pcall = pcall, error = error, tostring = tostring, unpack = unpack,
      rex = { args = request, call = function(method, args)
        local ok, result = pcall(call, method, args)
        if ok then return result end
        return nil, result
      end } }
    local answer = setfenv(assert(loadstring(command[8])), env)()
    return { wait = function() return { code = 0, stdout = vim.json.encode(answer), stderr = "" } end }
  end
end
local function run(step, _, ...) return core.run_step(call, step, target, ...) end
local function deliver(rex_call, validate, steps, overlay)
  vim.system = fake_rex(rex_call, steps)
  local ok, result = pcall(core.send, rex_call, target, original, "line one\nline two", nil, validate, run, overlay)
  vim.system = system
  return ok, result
end
local order = {}
local function recorded(inner)
  return function(method, args)
    order[#order + 1] = method == "block.event" and args.event.type or method:match("[^.]+$")
    return inner(method, args)
  end
end
local function validate() order[#order + 1] = "validate" end
events = {}
local steps = {}
assert(deliver(recorded(call), validate, steps))
assert(vim.deep_equal(steps, { "paste", "enter" }), vim.inspect(steps))
assert(vim.deep_equal(order, { "validate", "process", "modes", "input", "paste", "validate", "process", "key" }), vim.inspect(order))
assert(events[1].payload.text == "line one\nline two" and events[2].payload.key == "enter")
order, steps, input_calls = {}, {}, {}
assert(deliver(recorded(atomic_call), validate, steps))
assert(vim.deep_equal(order, { "validate", "process", "modes", "input" }) and #input_calls == 1, vim.inspect(order))
print("PASS one Rex process checks the pane, pastes, and submits, in the same order as separate calls")

-- A stale conversation, a changed process, and a pane without bracketed paste all stop before the paste.
events, input_calls = {}, {}
local sent_ok, why = deliver(call, function() error("stale conversation", 0) end, {})
assert(not sent_ok and why == "stale conversation" and #events == 0)
local function changed(method, args)
  if method == "com.superlogical.terminal.process" then return { foreground = { pid = 43, path = "/bin/zsh" } } end
  return call(method, args)
end
sent_ok, why = deliver(changed, function() end, {})
assert(not sent_ok and why:find("Destination process changed; copy instead", 1, true) and #events == 0, why)
sent_ok, why = deliver(changed, function() error("no active reply binding", 0) end, {})
assert(not sent_ok and why:find("Destination process changed; copy instead", 1, true) and #events == 0, why)
sent_ok, why = deliver(function(method, args)
  if method == "com.superlogical.terminal.modes" then return { modes = { { number = 2004, set = false } } } end
  return call(method, args)
end, function() end, {})
assert(not sent_ok and why:find("bracketed paste", 1, true) and #events == 0, why)
print("PASS a delivery in one Rex process stops before the paste when any check fails")

-- Without an answer the paste may have arrived, so it must never run again. A rex without `do` cannot have run it.
for _, case in ipairs({ { code = 1, stderr = "timeout" }, { code = 124 }, { code = 0, stdout = "" } }) do
  vim.system = function() return { wait = function() return case end } end
  sent_ok, why = pcall(core.send, call, target, original, "payload", nil, function() end, run)
  vim.system = system
  assert(not sent_ok and tostring(why):find("may already be in the agent", 1, true) and #events == 0, tostring(why))
  vim.system = function() return { wait = function() return case end } end
  sent_ok, why = pcall(core.run_step, call, "process", target) -- A question delivers nothing.
  vim.system = system
  assert(not sent_ok and not tostring(why):find("may already", 1, true), tostring(why))
end
vim.system = function() return { wait = function()
  return { code = 1, stdout = "", stderr = 'Error: unknown command "do" for "rex"' }
end } end
core.send(call, target, original, "payload", nil, function() end, run)
vim.system = system
assert(#events == 2 and events[2].type == "key")
print("PASS an unanswered delivery is never repeated, and an older rex CLI still delivers")

-- The last step gives focus back, and only while the view still has it.
local focused = {}
local function with_focus(focused_block)
  return function(method, args)
    if method == "session.view" then return { active_window_id = "w", windows = { { window_id = "w",
      focused_block_id = focused_block, layers = { { layout = { block_id = "owned-block", rect = { 0, 0, 1, 1 } } } } } } } end
    if method == "session.focus_block" then focused[#focused + 1] = args.block_id; return {} end
    return atomic_call(method, args)
  end
end
target.window_id = "w"
local _, restored = deliver(with_focus("view"), function() end, {}, "view")
assert(restored == true and vim.deep_equal(focused, { "owned-block" }))
_, restored = deliver(with_focus("elsewhere"), function() end, {}, "view")
assert(restored == true and #focused == 1)
_, restored = deliver(atomic_call, function() end, {}, "view") -- Rex refuses: the message still counts as sent.
assert(restored == false)
print("PASS a delivery gives focus back once and never fails because of it")

-- A submitted message then hides the view: only its own floating layer, and never after an insert.
local order
local function with_layers(layers, refuses)
  return function(method, args)
    if method == "session.view" then return { active_window_id = "w", windows = { { window_id = "w",
      focused_block_id = "view", layers = layers } } } end
    if method == "session.focus_block" then order[#order + 1] = "focus"; return {} end
    if method == "session.set_layer_state" then
      if refuses then error("bad_request", 0) end
      order[#order + 1] = args.layer_id .. " " .. args.state
      return {}
    end
    if method == "com.superlogical.terminal.input" then order[#order + 1] = "submit" end
    if method == "block.event" then order[#order + 1] = args.event.type; return {} end
    return atomic_call(method, args)
  end
end
local source = { layer_id = "tiled", kind = "tiled", blocks = { "owned-block" },
  layout = { block_id = "owned-block", rect = { 0, 0, 1, 1 } } }
local function layer(blocks) return { layer_id = "mine", kind = "floating", blocks = blocks } end
for _, case in ipairs({
  { { source, layer({ "view" }) }, false, { "submit", "focus", "mine minimized" }, true },
  { { source, layer({ "view", "added by you" }) }, false, { "submit", "focus" }, false },
  { { source, layer({ "another" }) }, false, { "submit", "focus" }, false },
  { { source, layer({ "view" }) }, true, { "submit", "focus" }, false },
}) do
  order = {}
  local back, hidden = core.send(with_layers(case[1], case[2]), target, original, "payload", nil, nil, nil, "view")
  assert(back == true and hidden == case[4] and vim.deep_equal(order, case[3]), vim.inspect({ order, back, hidden }))
end
order = {}
core.insert(with_layers({ source, layer({ "view" }) }), target, original, "payload", nil, nil, nil, "view")
assert(vim.deep_equal(order, { "paste", "focus" }), vim.inspect(order))
target.separate_tab = true -- A tab of its own closes at once.
assert(core.minimize(with_layers({ source, layer({ "view" }) }), target, "view") == false)
target.separate_tab = nil
print("PASS a submitted message hides only its own floating view, after focus is back")

-- Processes that wait since the view opened. The programs here are stand-ins that log every request.
local uv, folder = vim.uv, vim.fn.tempname()
vim.fn.mkdir(folder, "p")
local log = folder .. "/log"
local function program(name, body)
  vim.fn.writefile(vim.split("#!/bin/sh\nLOG='" .. log .. "'\n" .. body, "\n"), folder .. "/" .. name)
  uv.fs_chmod(folder .. "/" .. name, 448)
end
local function logged() return uv.fs_stat(log) and vim.fn.readfile(log) or {} end
program("rex", [[input=$(cat)
[ -n "$input" ] || exit 2
echo "$$ step" >> "$LOG"
echo '{"ok":true,"state":"sent","focused":true}']])
program("python3", [[case "$2" in serve) ;; *) echo "cold $2" >> "$LOG"; echo '{"sessionId":"cold"}'; exit ;; esac
while read -r line; do
  echo "$$ $line" >> "$LOG"
  case "$line" in
    *'"die"'*) exit ;;
    *'"refuse"'*) echo '1 "no binding"' ;;
    *) echo '0 {"sessionId":"served"}' ;;
  esac
done]])
local old_path, codex = vim.env.PATH, { agent = "Codex", pid = 42 }
vim.env.PATH = folder .. ":" .. old_path
local function ask(block)
  return pcall(core.agent_request, { session_id = "s", block_id = block }, codex, { op = "replies" })
end
core.get_ready("s", 2, true)
vim.wait(200, function() return false end)
assert(core.step_is_ready("s") and not core.step_is_ready("other") and #logged() == 0, "nothing runs before it is asked")
for _ = 1, 3 do -- Two were ready; the third starts its own.
  local state, done = core.run_step(call, "paste", { session_id = "s", block_id = "b" })
  assert(state == "sent" and done == true)
end
local lines = logged()
assert(#lines == 3 and lines[1] ~= lines[2] and lines[2] ~= lines[3], "each process delivers once: " .. vim.inspect(lines))
local fine, answer = ask("b")
assert(fine and answer.sessionId == "served", vim.inspect(answer))
fine, answer = ask("refuse")
assert(not fine and tostring(answer):find("no binding", 1, true), vim.inspect(answer))
local first, second = core.start_agent_request({ session_id = "s", block_id = "b" }, codex, { op = "replies" }),
  core.start_agent_request({ session_id = "s", block_id = "b" }, codex, { op = "replies" })
assert(second().sessionId == "cold" and first().sessionId == "served", "one request at a time")
fine, answer = ask("die") -- It only reads, so a checker that ends is asked again in a new process.
assert(fine and answer.sessionId == "cold", vim.inspect(answer))
vim.wait(700, function() return false end) -- The view stays open, so what was used is replaced.
assert(core.step_is_ready("s"))
fine, answer = ask("b")
assert(fine and answer.sessionId == "served", vim.inspect(answer))
vim.env.PATH = old_path
vim.fn.delete(folder, "rf")
print("PASS processes that are ready before a delivery run it once, and a lost one is replaced")
