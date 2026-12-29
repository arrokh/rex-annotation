-- Rex annotation entry point. Load this module from its installed repository.
local load_mode = ...
local pending = {}
local synced_servers = {}
local source_path = debug.getinfo(1, "S").source:gsub("^@", "")
local directory = assert(source_path:match("^(.*[/\\])"), "Missing plugin directory")
local root_directory = assert(directory:match("^(.*)[/\\]rex[/\\]$"), "Missing plugin root directory")

local plugin_opts = {}

local function call(method, args)
  local result, err = rex.call(method, args)
  if not result then error(err or (method .. " failed"), 0) end
  return result
end

local function inspect_client(ctx, source)
  local result, err = rex.call("client.inspect", { client_id = ctx.client_id })
  if result and result.client then return result.client end
  if ctx.server and ctx.server ~= "" and source and source.owner then
    local remote, rerr = rex.call("client.inspect", { client_id = source.owner })
    if remote and remote.client then return remote.client end
    err = rerr or err
  end
  if ctx.server and ctx.server ~= "" then
    local local_res = rex.exec({
      "zsh", "-l", "-c",
      'rex api call client.inspect "$1"',
      "rex-annotate-client",
      rex.json.encode({ client_id = ctx.client_id }),
    }, { timeout = 3 })
    if local_res and local_res.ok and local_res.stdout then
      local ok, decoded = pcall(rex.json.decode, local_res.stdout)
      if ok and type(decoded) == "table" and decoded.client then
        return decoded.client
      end
    end
  end
  error(err or "client.inspect failed", 0)
end

-- An RFC 3339 time in seconds since 1970, or nil. Rex trims trailing zeros from the fraction,
-- so the text alone does not sort.
local function rfc3339_seconds(text)
  if type(text) ~= "string" then return nil end
  local y, mo, d, h, mi, s, fraction, zone =
    text:match("^(%d%d%d%d)-(%d%d)-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(%.?%d*)(.*)$")
  if not y then return nil end
  local offset = 0
  if zone ~= "Z" and zone ~= "z" then
    local sign, zh, zm = zone:match("^([+-])(%d%d):(%d%d)$")
    if not sign then return nil end
    offset = (sign == "-" and -1 or 1) * (tonumber(zh) * 3600 + tonumber(zm) * 60)
  end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  if mo <= 2 then y = y - 1 end -- Days from the civil date: years start in March.
  local era = math.floor(y / 400)
  local year = y - era * 400
  local day = math.floor((153 * (mo > 2 and mo - 3 or mo + 9) + 2) / 5) + d - 1
  local days = era * 146097 + year * 365 + math.floor(year / 4) - math.floor(year / 100) + day - 719468
  return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s) + (tonumber("0" .. fraction) or 0) - offset
end

-- When the client last asked Rex to size this pane, or nil.
local function size_requested_at(ctx, block_id)
  local size = rex.call("com.superlogical.terminal.size", { session_id = ctx.session_id, block_id = block_id })
  local newest
  for _, request in ipairs(type(size) == "table" and size.desired or {}) do
    local at = request.client_id == ctx.client_id and rfc3339_seconds(request.updated_at)
    if at and (not newest or at > newest) then newest = at end
  end
  return newest
end

-- Rex gives an action the session's focused pane, which all clients share. Switching tabs on the
-- iPad does not move it; only a tap on another pane of a split tab does. The iPad does take
-- ownership of the panes it shows, and asks Rex to size them each time it shows their tab.
local function ipad_shown_pane(ctx)
  local panes, windows, count = {}, {}, 0
  for _, block in ipairs(call("session.list_blocks", { session_id = ctx.session_id }).blocks or {}) do
    if block.owner == ctx.client_id and block.placement == "placed" and block.window_id
      and block.creator_name == "com.superlogical.terminal" then
      if not windows[block.window_id] then windows[block.window_id], count = {}, count + 1 end
      table.insert(windows[block.window_id], block.block_id)
      panes[block.block_id] = true
    end
  end
  if count == 0 then return ctx.block_id, "server" end
  local window_id, from = next(windows), "ipad"
  if count > 1 then
    -- The iPad can keep a tab after you leave it (seen once an Annotate view closed there), and
    -- two iPad windows show two tabs. The tab it asked to size last is the one it showed last.
    local newest, tied
    window_id, from = nil, "ipad-latest"
    for id, ids in pairs(windows) do
      for _, block_id in ipairs(ids) do
        local at = size_requested_at(ctx, block_id)
        if at and (not newest or at > newest) then
          newest, window_id, tied = at, id, false
        elseif at and at == newest and id ~= window_id then
          tied = true
        end
      end
    end
    if not window_id or tied then return ctx.block_id, "server" end
  end
  local ids = windows[window_id]
  if #ids == 1 then return ids[1], from end
  for _, window in ipairs(call("session.view", { session_id = ctx.session_id }).windows or {}) do
    if window.window_id == window_id and panes[window.focused_block_id] then return window.focused_block_id, from end
  end
  return ctx.block_id, "server"
end

local function local_target(ctx)
  if not ctx.session_id or not ctx.block_id or not ctx.client_id then
    error("Run Annotate from a Rex terminal pane", 0)
  end
  local block_id = ctx.block_id
  local source = call("session.describe_block", { session_id = ctx.session_id, block_id = block_id }).block
  local server = call("server.status", {})
  local client = inspect_client(ctx, source)
  local platform = (client.info or {}).platform
  local principal = client.principal or {}
  local untagged_tailscale = principal.transport == "tailscale" and principal.kind == "tailscale"
    and (principal.tags == nil or next(principal.tags) == nil)
  local local_mac = platform == "macos" and principal.transport == "unix"
  local remote_mac = platform == "macos" and untagged_tailscale
  local ios = platform == "ios" and untagged_tailscale
  if not local_mac and not remote_mac and not ios then
    error("Annotation supports local macOS or macOS/iOS clients connected through Tailscale", 0)
  end
  local pane_from
  if ios and not (ctx.server and ctx.server ~= "") then
    block_id, pane_from = ipad_shown_pane(ctx)
    if block_id ~= ctx.block_id then
      source = call("session.describe_block", { session_id = ctx.session_id, block_id = block_id }).block
    end
  end
  if source.creator_name ~= "com.superlogical.terminal" or not source.window_id then
    error("Annotate needs a placed terminal pane", 0)
  end
  if not server.host_id or source.host_id ~= server.host_id then
    error("Annotation requires the source pane to run on the Rex server host", 0)
  end
  -- iPad keeps its own tab by default: floating layers did not take typing there.
  local ios_overlay = ios and plugin_opts.ios_placement == "overlay"
  local debug_record
  if plugin_opts.debug then
    -- Read focus now: opening the view moves it. Labels and IDs only, no transcript text.
    local view = call("session.view", { session_id = ctx.session_id })
    local function window(id)
      for _, item in ipairs(view.windows or {}) do if item.window_id == id then return item end end
    end
    local source_window, active = window(source.window_id), window(view.active_window_id)
    debug_record = {
      origin = ctx.origin, platform = platform, client_id = ctx.client_id, block_id = block_id,
      block_label = source.label, source_window_id = source.window_id, source_tab = source_window and source_window.label,
      active_window_id = view.active_window_id, active_tab = active and active.label,
      focused_block_id = active and active.focused_block_id,
      server_block_id = ctx.block_id, pane_from = pane_from,
    }
  end
  -- What runs in the pane now. The view needs it first, and asking from there takes a new process.
  local asked, process = pcall(rex.call, "com.superlogical.terminal.process",
    { session_id = ctx.session_id, block_id = block_id, args = {} })
  local foreground = asked and type(process) == "table" and process.foreground
  if type(foreground) == "table" then
    process = { last_exit = process.last_exit, foreground = { pid = foreground.pid, path = foreground.path,
      script = foreground.script, argv0 = foreground.argv0, name = foreground.name, cwd = foreground.cwd } }
  else
    process = nil -- The view asks.
  end
  return {
    session_id = ctx.session_id, block_id = block_id, process = process,
    window_id = source.window_id, client_id = ctx.client_id,
    clipboard = local_mac or remote_mac, separate_tab = ios and not ios_overlay, ios = ios,
    debug = debug_record,
    remote = ctx.server ~= nil and ctx.server ~= "",
    auto_open_latest = plugin_opts.auto_open_latest,
    heading = plugin_opts.heading,
    init = not (ctx.server and ctx.server ~= "") and plugin_opts.init or nil, -- The file is only on this machine.
    keys = plugin_opts.keys,
    theme = plugin_opts.theme,
    strip_file_urls = plugin_opts.strip_file_urls,
    render_markdown = plugin_opts.render_markdown == nil and true or plugin_opts.render_markdown,
    summary = plugin_opts.summary == nil and true or plugin_opts.summary,
  }
end

local found_programs = {}

-- Looking a program up starts four processes, so remember the answer while its file exists.
local function executable(name)
  local known = found_programs[name] and io.open(found_programs[name], "r")
  if known then
    known:close()
    return found_programs[name]
  end
  local candidates = { "/opt/homebrew/bin/" .. name, "/usr/local/bin/" .. name, "/usr/bin/" .. name }
  local login_found = rex.exec({ "zsh", "-l", "-c", 'command -v "$1"', "rex-annotate-which", name }, { timeout = 3 })
  local login_resolved = login_found and login_found.ok and (login_found.stdout or ""):match("^(/[^\r\n]+)")
  if login_resolved then table.insert(candidates, 1, login_resolved) end
  local found = rex.exec({ "/usr/bin/which", name }, { timeout = 3 })
  local resolved = found and found.ok and (found.stdout or ""):match("^(/[^\r\n]+)")
  if resolved then table.insert(candidates, 1, resolved) end
  for _, candidate in ipairs(candidates) do
    local result = rex.exec({ candidate, "--version" }, { timeout = 3 })
    if result and result.ok then
      found_programs[name] = candidate
      return candidate
    end
  end
  error(name .. " is unavailable; install it on PATH or with Homebrew", 0)
end

local function sync_remote_runtime(server_name)
  if synced_servers[server_name] then return end
  local script = [[
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/rex-annotation"
cp -R "$2" "$3" "$tmp/rex-annotation/" || exit 1
find "$tmp/rex-annotation" -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true
rex --server "$1" cp -r "$tmp/rex-annotation" :.cache
]]
  local result = rex.exec({
    "zsh", "-l", "-c",
    script,
    "rex-annotate-sync",
    server_name,
    root_directory .. "/rex",
    root_directory .. "/integrations",
  }, { timeout = 15 })
  if not result or not result.ok then
    error("Could not sync rex-annotation helpers to " .. tostring(server_name) .. ": "
      .. tostring(result and (result.stderr or result.stdout) or "unknown error"), 0)
  end
  synced_servers[server_name] = true
end

local function holds(blocks, block_id)
  for _, item in ipairs(blocks or {}) do
    if item == block_id or (type(item) == "table" and item.block_id == block_id) then return true end
  end
  return false
end

-- Ask the client to show a tab; the server's view lists tabs in client order.
local function goto_tab(view, window_id)
  if not (rex.client and rex.client.queue) then return end
  pcall(function()
    for index, window in ipairs(view.windows or {}) do
      if window.window_id == window_id then
        rex.client.queue("client.tab.goto", { index = index })
        break
      end
    end
  end)
end

-- The iPad app keeps its keyboard on the old pane when the server moves focus to a floating
-- layer. Ask that app to show the window again, so it takes the server's focus.
local function select_window(ctx, window_id)
  if not (rex.client and rex.client.queue) then return end
  pcall(rex.client.queue, "session.select", { session_id = ctx.session_id, window_id = window_id })
end

-- Bring back a view that is already open for this pane. Reopening would lose its unsent notes.
local function focus_existing(ctx, block, target)
  local view = call("session.view", { session_id = ctx.session_id })
  local layer_id
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      if layer.kind == "floating" and layer.layer_id and holds(layer.blocks, block.block_id) then layer_id = layer.layer_id end
    end
  end
  if layer_id then
    call("session.set_layer_state", { session_id = ctx.session_id, layer_id = layer_id, state = "normal", focus = true })
  else
    call("session.focus_block", { session_id = ctx.session_id, block_id = block.block_id })
  end
  if target.separate_tab then goto_tab(view, block.window_id)
  elseif target.ios then select_window(ctx, block.window_id) end
  return { block_ids = { block.block_id }, window_id = block.window_id, layer_id = layer_id, existing = true }
end

local function open_panel(ctx, panel)
  local target = local_target(ctx)
  if panel.mode then target.mode = panel.mode end
  local key = (ctx.server or "local") .. "/" .. ctx.session_id .. "/" .. target.block_id .. "/" .. panel.id
  if pending[key] then error("A " .. panel.title:lower() .. " view is already opening", 0) end
  pending[key] = true
  local ok, result = pcall(function()
    local label = panel.block_label .. ": " .. target.block_id
    local blocks = call("session.list_blocks", { session_id = ctx.session_id }).blocks or {}
    for _, block in ipairs(blocks) do
      if block.label == label then return focus_existing(ctx, block, target) end
    end

    local core_path = directory .. "annotate_core.lua"
    local core_file = io.open(core_path, "r")
    if not core_file then error("Missing plugin helper " .. core_path .. "; reinstall rex-annotation", 0) end
    core_file:close()
    local core = dofile(core_path)
    local target_json = rex.json.encode(target)
    local command
    if ctx.server and ctx.server ~= "" then
      sync_remote_runtime(ctx.server)
      command = {
        "zsh", "-l", "-c",
        string.format(
          'REX_ANNOTATE_TARGET="$1" exec nvim --noplugin -u NONE -i NONE -n '
            .. '--cmd "set nomodeline noswapfile noundofile nobackup nowritebackup" '
            .. '-c "lua dofile(vim.fn.expand(\'~/.cache/rex-annotation/rex/%s\')).start(vim.json.decode(vim.env.REX_ANNOTATE_TARGET))"',
          panel.view
        ),
        "rex-annotate",
        target_json,
      }
    else
      local program = executable("nvim")
      local view = directory .. panel.view
      local file = io.open(view, "r")
      if not file then error("Missing plugin helper " .. view .. "; reinstall rex-annotation", 0) end
      file:close()
      command = { "zsh", "-l", "-c", 'exec "$@"', "rex-annotate",
        program, "--noplugin", "-u", "NONE", "-i", "NONE", "-n",
        "--cmd", "set nomodeline noswapfile noundofile nobackup nowritebackup",
        "-c", string.format("lua dofile(%q).start(vim.json.decode(%q))", view, target_json) }
    end

    local layer_bg = type(plugin_opts.background) == "string" and plugin_opts.background
      or plugin_opts.theme ~= "terminal" and "#161922" or nil
    local layout = { block = { flavor = "com.superlogical.terminal.shell", label = label,
      options = { shell = "none", login = false, command = command,
        theme = layer_bg and { background = layer_bg } or nil,
        exit = { on_completion = true, quick_exit_threshold_ms = 0 } } } }
    local placement
    if target.separate_tab then
      placement = call("session.new_window", { session_id = ctx.session_id, window_label = panel.window_label,
        layout = layout, focus = true })
    else
      local bounds_opt = plugin_opts.bounds
      if target.ios and bounds_opt == nil then bounds_opt = { width = 1, height = 0.9 } end
      local bounds = core.overlay_bounds(call("session.view", { session_id = ctx.session_id }), target, bounds_opt)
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
        if view.active_window_id == placement.window_id then goto_tab(view, placement.window_id) end
      end)
    elseif target.ios then
      -- new_layer focuses it on the server; raise it as well. The iPad app showed the pane
      -- but kept its keyboard on the old one, so also ask that app to show the tab again.
      rex.call("session.set_layer_state", { session_id = ctx.session_id, layer_id = placement.layer_id,
        state = "normal", focus = true })
      select_window(ctx, target.window_id)
    end
    return placement
  end)
  pending[key] = nil
  if not ok then error(result, 0) end
  return result
end

local M = {}
local registered_default = false

local function bind_keys(key_opt, action_name, defaults)
  if key_opt == false then
    return
  end
  if type(key_opt) == "string" then
    if key_opt ~= "" then
      rex.bind(key_opt, action_name)
    end
  elseif type(key_opt) == "table" then
    for _, key in ipairs(key_opt) do
      if type(key) == "string" and key ~= "" then
        rex.bind(key, action_name)
      end
    end
  else
    for _, key in ipairs(defaults) do
      rex.bind(key, action_name)
    end
  end
end

function M.setup(opts)
  if opts == nil and registered_default then
    return M
  end
  registered_default = (opts == nil)
  opts = opts or {}
  if opts.keys ~= nil then dofile(directory .. "annotate_keys.lua").resolve(opts.keys) end -- Report a mistake now.
  assert(opts.init == nil or type(opts.init) == "string" and opts.init:find("^/"),
    "init must be the full path of a Lua file")
  assert(opts.theme == nil or opts.theme == "bundled" or opts.theme == "terminal",
    'theme must be "bundled" or "terminal"')
  plugin_opts = opts
  rex.action{
    name = "annotate_open", title = "Annotate", category = "rex-annotation", args = {},
    keywords = "annotations agent reply terminal output comment",
    description = "Pick an agent reply or capture terminal output; annotate, copy, insert, or send",
    run = function(ctx)
      return open_panel(ctx, { id = "annotation", title = "Annotation", block_label = "Annotation",
        window_label = "Annotations", view = "annotate_view.lua" })
    end,
  }
  rex.action{
    name = "bookmarks_open", title = "Bookmark", category = "rex-annotation", args = {},
    keywords = "bookmarks saved messages snippets",
    description = "Browse, create, edit, and remove bookmarks shared across coding agents",
    run = function(ctx)
      return open_panel(ctx, { id = "bookmarks", title = "Bookmarks", block_label = "Bookmarks",
        window_label = "Bookmarks", view = "annotate_view.lua", mode = "bookmarks" })
    end,
  }
  -- Match hardware events that identify the physical O or B key instead of layout text.
  bind_keys(opts.key, "annotate_open", { "ctrl+s>o", "cmd+shift+o", "cmd+shift+[KeyO]" })
  bind_keys(opts.bookmarks_key, "bookmarks_open", { "ctrl+s>b", "cmd+shift+b", "cmd+shift+[KeyB]" })
  return M
end

if load_mode ~= "module" then
  M.setup()
end

return M
