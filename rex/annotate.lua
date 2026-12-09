-- Rex annotation entry point. Load this module from its installed repository.
local pending = {}
local source_path = debug.getinfo(1, "S").source:gsub("^@", "")
local directory = assert(source_path:match("^(.*[/\\])"), "Missing plugin directory")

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
  }
end

local function executable(name)
  local found = rex.exec({ "/usr/bin/which", name }, { timeout = 3 })
  local candidates = { "/opt/homebrew/bin/" .. name, "/usr/local/bin/" .. name, "/usr/bin/" .. name }
  local resolved = found and found.ok and (found.stdout or ""):match("^(/[^\r\n]+)")
  if resolved then table.insert(candidates, 1, resolved) end
  for _, candidate in ipairs(candidates) do
    local result = rex.exec({ candidate, "--version" }, { timeout = 3 })
    if result and result.ok then return candidate end
  end
  error(name .. " is unavailable; install it on PATH or with Homebrew", 0)
end

local function open_panel(ctx, panel)
  local target = local_target(ctx)
  if panel.mode then target.mode = panel.mode end
  local key = ctx.session_id .. "/" .. ctx.block_id .. "/" .. panel.id
  if pending[key] then error("A " .. panel.title:lower() .. " view is already opening", 0) end
  pending[key] = true
  local ok, result = pcall(function()
    local label = panel.block_label .. ": " .. ctx.block_id
    local blocks = call("session.list_blocks", { session_id = ctx.session_id }).blocks or {}
    for _, block in ipairs(blocks) do
      if block.label == label then error("This pane already has a " .. panel.title:lower() .. " view; close it first", 0) end
    end

    local core_path = directory .. "annotate_core.lua"
    local core_file = io.open(core_path, "r")
    if not core_file then error("Missing plugin helper " .. core_path .. "; reinstall rex-annotation", 0) end
    core_file:close()
    local core = dofile(core_path)
    local target_json = rex.json.encode(target)
    local program = executable("nvim")
    local view = directory .. panel.view
    local file = io.open(view, "r")
    if not file then error("Missing plugin helper " .. view .. "; reinstall rex-annotation", 0) end
    file:close()
    local command = { program, "--noplugin", "-u", "NONE", "-i", "NONE", "-n",
      "--cmd", "set nomodeline noswapfile noundofile nobackup nowritebackup",
      "-c", string.format("lua dofile(%q).start(vim.json.decode(%q))", view, target_json) }

    local layout = { block = { flavor = "com.superlogical.terminal.shell", label = label,
      options = { shell = "none", login = false, command = command,
        exit = { on_completion = true, quick_exit_threshold_ms = 0 } } } }
    local placement
    if target.separate_tab then
      placement = call("session.new_window", { session_id = ctx.session_id, window_label = panel.window_label,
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

rex.action{
  name = "annotate_open", title = "Annotate Agent Reply or Terminal Output", category = "Annotations", args = {},
  description = "Pick an agent reply or capture terminal output; annotate, copy, insert, or send",
  run = function(ctx)
    return open_panel(ctx, { id = "annotation", title = "Annotation", block_label = "Annotation",
      window_label = "Annotations", view = "annotate_view.lua" })
  end,
}
rex.action{
  name = "bookmarks_open", title = "Bookmarks", category = "Bookmarks", args = {},
  description = "Browse, create, edit, and remove bookmarks shared across coding agents",
  run = function(ctx)
    return open_panel(ctx, { id = "bookmarks", title = "Bookmarks", block_label = "Bookmarks",
      window_label = "Bookmarks", view = "annotate_view.lua", mode = "bookmarks" })
  end,
}
rex.bind("ctrl+s>o", "annotate_open")
rex.bind("ctrl+s>b", "bookmarks_open")
rex.bind("cmd+shift+o", "annotate_open")
-- Match hardware events that identify the physical O key instead of layout text.
rex.bind("cmd+shift+[KeyO]", "annotate_open")
