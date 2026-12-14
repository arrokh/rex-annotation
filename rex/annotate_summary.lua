-- Asynchronous on-device reply summarization (default: macOS `/usr/bin/fm`) with disk cache.
local M = {}

local MAX_CACHE_ENTRIES = 500
local DEFAULT_MAX_REPLIES = 20
local DEFAULT_CONCURRENCY = 2
local DEFAULT_TIMEOUT_MS = 15000
local MAX_PROMPT_CHARS = 2400
local HEAD_CHARS = 1600
local TAIL_CHARS = 600

M.DEFAULT_INSTRUCTIONS = "Summarize this assistant reply in one short line (8-12 words max) "
  .. "so the reader can pick which reply to review. "
  .. "Plain text only: no quotes, no markdown, no bullet points, no preamble."

function M.default_cmd()
  return {
    "/usr/bin/fm",
    "respond",
    "--no-stream",
    "--greedy",
    "--guardrails",
    "permissive-content-transformations",
    "--instructions",
    M.DEFAULT_INSTRUCTIONS,
  }
end

local function cache_path(cache_home)
  local base = cache_home
  if not base or base == "" then
    base = vim.env.XDG_CACHE_HOME
  end
  if not base or base == "" then
    local home = vim.env.HOME
    if not home or home == "" then return nil end
    base = home .. "/.cache"
  end
  return base .. "/rex-annotation/summaries.json"
end

local function ensure_dir(path)
  local uv = vim.uv or vim.loop
  if not uv then return false end
  local stat = uv.fs_stat(path)
  if stat then return stat.type == "directory" end
  local parent = path:match("^(.*)/[^/]+$")
  if parent and parent ~= "" and parent ~= path then
    if not ensure_dir(parent) then return false end
  end
  local ok = pcall(uv.fs_mkdir, path, 448) -- 0700
  if not ok then
    stat = uv.fs_stat(path)
    return stat ~= nil and stat.type == "directory"
  end
  return true
end

function M.load_cache(cache_home)
  local path = cache_path(cache_home)
  if not path then return {} end
  local file = io.open(path, "r")
  if not file then return {} end
  local raw = file:read("*a")
  file:close()
  if not raw or raw == "" then return {} end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" or type(decoded.entries) ~= "table" then
    return {}
  end
  local entries = {}
  for key, entry in pairs(decoded.entries) do
    if type(key) == "string" and type(entry) == "table" and type(entry.text) == "string" and entry.text ~= "" then
      entries[key] = { text = entry.text, seen_at = tonumber(entry.seen_at) or 0 }
    end
  end
  return entries
end

function M.save_cache(entries, cache_home)
  local path = cache_path(cache_home)
  if not path or type(entries) ~= "table" then return false end
  local dir = path:match("^(.*)/[^/]+$")
  if not dir or not ensure_dir(dir) then return false end

  local list = {}
  for key, entry in pairs(entries) do
    if type(key) == "string" and type(entry) == "table" and type(entry.text) == "string" and entry.text ~= "" then
      list[#list + 1] = { key = key, text = entry.text, seen_at = tonumber(entry.seen_at) or 0 }
    end
  end
  if #list > MAX_CACHE_ENTRIES then
    table.sort(list, function(a, b) return a.seen_at > b.seen_at end)
    while #list > MAX_CACHE_ENTRIES do list[#list] = nil end
  end
  local pruned = {}
  for _, item in ipairs(list) do
    pruned[item.key] = { text = item.text, seen_at = item.seen_at }
  end

  local ok_json, encoded = pcall(vim.json.encode, { version = 1, entries = pruned })
  if not ok_json then return false end

  local uv = vim.uv or vim.loop
  if not uv then return false end
  local tmp = string.format("%s.tmp.%d.%d", path, vim.fn.getpid(), math.random(100000, 999999))
  local fd = uv.fs_open(tmp, "w", 384) -- 0600
  if not fd then return false end
  local write_ok = pcall(uv.fs_write, fd, encoded .. "\n", 0)
  pcall(uv.fs_close, fd)
  if not write_ok then
    pcall(uv.fs_unlink, tmp)
    return false
  end
  local rename_ok = pcall(uv.fs_rename, tmp, path)
  if not rename_ok then
    pcall(uv.fs_unlink, tmp)
    return false
  end
  return true
end

function M.prepare_prompt(reply_or_text)
  local text, user_prompt
  if type(reply_or_text) == "table" then
    text = reply_or_text.text
    user_prompt = reply_or_text.prompt
  else
    text = reply_or_text
  end
  if type(text) ~= "string" then return "" end
  local cleaned = text:gsub("[%z\1-\8\11-\31\127]", " ")
  if #cleaned > MAX_PROMPT_CHARS then
    local head = vim.fn.strcharpart(cleaned, 0, HEAD_CHARS)
    local total = vim.fn.strchars(cleaned)
    local tail = vim.fn.strcharpart(cleaned, math.max(0, total - TAIL_CHARS), TAIL_CHARS)
    cleaned = head .. "\n...\n" .. tail
  end
  if type(user_prompt) == "string" and user_prompt ~= "" then
    local p = vim.trim(user_prompt:gsub("[%c]", " "):gsub("%s+", " "))
    p = vim.fn.strcharpart(p, 0, 240)
    if p ~= "" then
      return "User request: " .. p .. "\n\nAssistant reply:\n" .. cleaned
    end
  end
  return cleaned
end

function M.clean_summary(raw)
  if type(raw) ~= "string" then return nil end
  local first
  for line in raw:gmatch("[^\r\n]+") do
    local trimmed = vim.trim(line)
    if trimmed ~= "" then
      first = trimmed
      break
    end
  end
  if not first then return nil end
  first = first:gsub("^#*%s*", "")
  first = first:gsub("^[-*•]%s+", "")
  first = first:gsub("^[Ss]ummary:%s*", "")
  first = first:gsub('^"(.*)"$', "%1")
  first = first:gsub("^'(.*)'$", "%1")
  first = first:gsub("[%c]", " "):gsub("%s+", " ")
  first = vim.trim(first)
  if first == "" then return nil end
  return vim.fn.strcharpart(first, 0, 100)
end

local function resolve_opts(raw)
  if raw == false then return { enabled = false } end
  local opts = type(raw) == "table" and raw or {}
  if opts.enabled == false then return { enabled = false } end
  return {
    enabled = true,
    cmd = type(opts.cmd) == "table" and #opts.cmd > 0 and opts.cmd or M.default_cmd(),
    max_replies = tonumber(opts.max_replies) or DEFAULT_MAX_REPLIES,
    concurrency = math.max(1, tonumber(opts.concurrency) or DEFAULT_CONCURRENCY),
    timeout_ms = tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS,
    cache_home = opts.cache_home,
    system = opts.system or vim.system,
  }
end

function M.start(items, raw_opts, callbacks)
  callbacks = callbacks or {}
  local opts = resolve_opts(raw_opts)
  local noop = { cached = {}, pending = {}, cancel = function() end }
  if not opts.enabled or type(items) ~= "table" or #items == 0 then
    return noop
  end

  local cache = M.load_cache(opts.cache_home)
  local cached = {}
  local queue = {}
  local now = os.time()
  for _, item in ipairs(items) do
    local entry = item.key and cache[item.key]
    if entry and type(entry.text) == "string" and entry.text ~= "" then
      cached[item.row] = entry.text
      entry.seen_at = now
    elseif #queue < opts.max_replies then
      queue[#queue + 1] = item
    end
  end

  local pending = {}
  local executable = opts.cmd[1]
  local can_run = opts.system ~= vim.system or (type(executable) == "string" and vim.fn.executable(executable) == 1)
  if not can_run or #queue == 0 then
    return { cached = cached, pending = pending, cancel = function() end }
  end

  for _, item in ipairs(queue) do
    pending[item.row] = true
  end

  local canceled = false
  local active = {}
  local next_index = 1
  local running = 0

  local function finish_one(item, summary)
    if canceled then return end
    if summary and item.key then
      cache[item.key] = { text = summary, seen_at = os.time() }
      M.save_cache(cache, opts.cache_home)
      if callbacks.on_summary then
        pcall(callbacks.on_summary, item.row, summary)
      end
    elseif callbacks.on_done then
      pcall(callbacks.on_done, item.row)
    end
  end

  local function pump()
    while not canceled and running < opts.concurrency and next_index <= #queue do
      local item = queue[next_index]
      next_index = next_index + 1
      local prompt = M.prepare_prompt(item.reply)
      if prompt == "" then
        if callbacks.on_done then
          vim.schedule(function()
            if not canceled then pcall(callbacks.on_done, item.row) end
          end)
        end
      else
        running = running + 1
        local ok, job = pcall(opts.system, opts.cmd, {
          stdin = prompt,
          text = true,
          timeout = opts.timeout_ms,
        }, function(result)
          vim.schedule(function()
            active[item.row] = nil
            running = math.max(0, running - 1)
            local summary
            if result and result.code == 0 then
              summary = M.clean_summary(result.stdout)
            end
            finish_one(item, summary)
            pump()
          end)
        end)
        if ok and job then
          active[item.row] = job
        else
          running = math.max(0, running - 1)
          vim.schedule(function()
            if not canceled and callbacks.on_done then pcall(callbacks.on_done, item.row) end
            pump()
          end)
        end
      end
    end
  end

  pump()

  return {
    cached = cached,
    pending = pending,
    cancel = function()
      canceled = true
      for row, job in pairs(active) do
        active[row] = nil
        if type(job) == "table" and type(job.kill) == "function" then
          pcall(job.kill, job, "sigterm")
        end
      end
    end,
  }
end

return M
