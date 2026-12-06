-- Rex annotation entry point. Load this module from its installed repository.
local pending = {}
local source_path = debug.getinfo(1, "S").source:gsub("^@", "")
local directory = assert(source_path:match("^(.*[/\\])"), "Missing plugin directory")

local plugin_opts = {}

local function call(method, args)
  local result, err = rex.call(method, args)
  if not result then error(err or (method .. " failed"), 0) end
  return result
end

local function local_target(ctx)
  if not ctx.session_id or not ctx.block_id or not ctx.client_id then
    error("Run Annotate from a Rex terminal pane", 0)
  end
  local source = call("session.describe_block", { session_id = ctx.session_id, block_id = ctx.block_id }).block
  local server = call("server.status", {})
  local client = call("client.inspect", { client_id = ctx.client_id }).client
  if source.creator_name ~= "com.superlogical.terminal" or not source.window_id then
    error("Annotate needs a placed terminal pane", 0)
  end
  if not server.host_id or source.host_id ~= server.host_id then
    error("Annotation requires the source pane to run on the Rex server host", 0)
  end
  local platform = (client.info or {}).platform
  local principal = client.principal or {}
  local local_mac = platform == "macos" and principal.transport == "unix"
  local ios = platform == "ios" and principal.transport == "tailscale" and principal.kind == "tailscale"
    and (principal.tags == nil or next(principal.tags) == nil)
  if not local_mac and not ios then
    error("Annotation supports local macOS or iPhone/iPad clients connected through Tailscale", 0)
  end
  return {
    session_id = ctx.session_id, block_id = ctx.block_id,
    window_id = source.window_id, client_id = ctx.client_id, clipboard = local_mac, separate_tab = ios,
    auto_open_latest = plugin_opts.auto_open_latest,
    heading = plugin_opts.heading,
    strip_file_urls = plugin_opts.strip_file_urls,
    summary = plugin_opts.summary == nil and true or plugin_opts.summary,
  }
end

local function executable(name)
  local candidates = { "/opt/homebrew/bin/" .. name, "/usr/local/bin/" .. name, "/usr/bin/" .. name }
  local login_found = rex.exec({ "zsh", "-l", "-c", 'command -v "$1"', "rex-annotate-which", name }, { timeout = 3 })
  local login_resolved = login_found and login_found.ok and (login_found.stdout or ""):match("^(/[^\r\n]+)")
  if login_resolved then table.insert(candidates, 1, login_resolved) end
  local found = rex.exec({ "/usr/bin/which", name }, { timeout = 3 })
  local resolved = found and found.ok and (found.stdout or ""):match("^(/[^\r\n]+)")
  if resolved then table.insert(candidates, 1, resolved) end
  for _, candidate in ipairs(candidates) do
    local result = rex.exec({ candidate, "--version" }, { timeout = 3 })
    if result and result.ok then return candidate end
  end
  error(name .. " is unavailable; install it on PATH or with Homebrew", 0)
end

local function open_annotation(ctx)
  local target = local_target(ctx)
  local key = ctx.session_id .. "/" .. ctx.block_id
  if pending[key] then error("An annotation view is already opening", 0) end
  pending[key] = true
  local ok, result = pcall(function()
    local label = "Annotation: " .. ctx.block_id
    local blocks = call("session.list_blocks", { session_id = ctx.session_id }).blocks or {}
    for _, block in ipairs(blocks) do
      if block.label == label then error("This pane already has an annotation view; close it first", 0) end
    end

    local core_path = directory .. "annotate_core.lua"
    local core_file = io.open(core_path, "r")
    if not core_file then error("Missing plugin helper " .. core_path .. "; reinstall rex-annotation", 0) end
    core_file:close()
    local core = dofile(core_path)
    local target_json = rex.json.encode(target)
    local program = executable("nvim")
    local view = directory .. "annotate_view.lua"
    local file = io.open(view, "r")
    if not file then error("Missing plugin helper " .. view .. "; reinstall rex-annotation", 0) end
    file:close()
    local command = { "zsh", "-l", "-c", 'exec "$@"', "rex-annotate",
      program, "--noplugin", "-u", "NONE", "-i", "NONE", "-n",
      "--cmd", "set nomodeline noswapfile noundofile nobackup nowritebackup",
      "-c", string.format("lua dofile(%q).start(vim.json.decode(%q))", view, target_json) }

    local layer_bg = type(plugin_opts.background) == "string" and plugin_opts.background or "#161922"
    local layout = { block = { flavor = "com.superlogical.terminal.shell", label = label,
      options = { shell = "none", login = false, command = command,
        theme = { background = layer_bg },
        exit = { on_completion = true, quick_exit_threshold_ms = 0 } } } }
    local placement
    if target.separate_tab then
      placement = call("session.new_window", { session_id = ctx.session_id, window_label = "Annotations",
        layout = layout, focus = true })
    else
      local bounds = core.overlay_bounds(call("session.view", { session_id = ctx.session_id }), target)
      placement = call("session.new_layer", { session_id = ctx.session_id, window_id = target.window_id,
        bounds = bounds, focus = true, layout = layout })
    end
    local released, release_error = rex.call("session.disown_block", {
      session_id = ctx.session_id, block_ids = placement.block_ids,
    })
    if not released then
      local _, cleanup_error
      if target.separate_tab then
        _, cleanup_error = rex.call("session.close_window", { session_id = ctx.session_id, window_id = placement.window_id })
      else
        _, cleanup_error = rex.call("session.close_layer", { session_id = ctx.session_id, layer_id = placement.layer_id })
      end
      error(tostring(release_error) .. (cleanup_error and ("; cleanup failed: " .. cleanup_error) or ""), 0)
    end
    if target.separate_tab and rex.client and rex.client.queue then
      -- Ask the initiating app to switch tabs, not just the server to track focus.
      -- If the client cannot switch, keep the tab open for manual selection.
      pcall(function()
        local view = call("session.view", { session_id = ctx.session_id })
        if view.active_window_id ~= placement.window_id then return end
        for index, window in ipairs(view.windows or {}) do
          if window.window_id == placement.window_id then
            rex.client.queue("client.tab.goto", { index = index })
            break
          end
        end
      end)
    end
    return placement
  end)
  pending[key] = nil
  if not ok then error(result, 0) end
  return result
end

local M = {}

function M.setup(opts)
  opts = opts or {}
  plugin_opts = opts
  rex.action{
    name = "annotate_open", title = "Annotate Agent Reply or Terminal Output", category = "Annotations", args = {},
    description = "Pick an agent reply or capture terminal output; annotate, copy, insert, or send",
    run = function(ctx) return open_annotation(ctx) end,
  }
  if opts.key == false then
    return M
  end
  if type(opts.key) == "string" then
    rex.bind(opts.key, "annotate_open")
  elseif type(opts.key) == "table" then
    for _, key in ipairs(opts.key) do
      if type(key) == "string" and key ~= "" then
        rex.bind(key, "annotate_open")
      end
    end
  else
    rex.bind("ctrl+s>o", "annotate_open")
    rex.bind("cmd+shift+o", "annotate_open")
    -- Match hardware events that identify the physical O key instead of layout text.
    rex.bind("cmd+shift+[KeyO]", "annotate_open")
  end
  return M
end

return M
