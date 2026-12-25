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
  assert(not sent_ok and tostring(why):find("draft kept", 1, true) and #events == 0, tostring(why))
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
