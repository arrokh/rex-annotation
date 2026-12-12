-- Shared, local bookmarks UI. It does not inspect or contact the current agent.
local source = debug.getinfo(1, "S").source:sub(2)
local directory = assert(source:match("^(.*[/\\])"), "Missing bookmarks view directory")
local M = {}

local function scratch(lines)
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.bo[buffer].swapfile = false
  vim.bo[buffer].undofile = false
  vim.bo[buffer].undolevels = -1
  vim.bo[buffer].modeline = false
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.bo[buffer].modifiable = false
  return buffer
end

local function mapping(buffer, mode, key, callback)
  vim.keymap.set(mode, key, callback, { buffer = buffer, silent = true, nowait = true })
end

local function notify(message)
  vim.notify(tostring(message), vim.log.levels.WARN, { title = "Rex Bookmarks" })
end

-- Mirror the title rules in integrations/bookmark_store.py _text() so an
-- invalid title is caught at the prompt, not after the body is typed.
-- Python str.strip() also removes Unicode whitespace that vim.trim() keeps,
-- such as U+00A0, so strip the same UTF-8 sequences here.
local python_whitespace = {
  "\t", "\n", "\v", "\f", "\r", "\28", "\29", "\30", "\31", " ",
  "\194\133", "\194\160", "\225\154\128",
  "\226\128\128", "\226\128\129", "\226\128\130", "\226\128\131",
  "\226\128\132", "\226\128\133", "\226\128\134", "\226\128\135",
  "\226\128\136", "\226\128\137", "\226\128\138", "\226\128\168",
  "\226\128\169", "\226\128\175", "\226\129\159", "\227\128\128",
}

local function trim_title(title)
  -- Keep indices into the original string; repeatedly shortening it would
  -- copy the remaining title once per whitespace character.
  local first, last = 1, #title
  while first <= last do
    local found = false
    for _, whitespace in ipairs(python_whitespace) do
      local next_last = first + #whitespace - 1
      if next_last <= last and title:sub(first, next_last) == whitespace then
        first = next_last + 1
        found = true
        break
      end
    end
    if not found then break end
  end
  while first <= last do
    local found = false
    for _, whitespace in ipairs(python_whitespace) do
      local previous_first = last - #whitespace + 1
      if previous_first >= first and title:sub(previous_first, last) == whitespace then
        last = previous_first - 1
        found = true
        break
      end
    end
    if not found then break end
  end
  if first == 1 and last == #title then return title end
  return title:sub(first, last)
end

local function valid_title(title)
  local trimmed = trim_title(title)
  if trimmed == "" then return nil, "title must not be blank" end
  if title:find("[%z\1-\8\11\12\14-\31\127]") then
    return nil, "title contains an unsupported control character"
  end
  if title:find("[\r\n\t]") then return nil, "title must be one line" end
  return trimmed
end

local function guarded(fn)
  return function(...)
    local ok, err = pcall(fn, ...)
    if not ok then notify(err) end
  end
end

local function bookmark_rows(bookmarks)
  local lines = { "j/k move · Enter view · / search · q close", "" }
  local rows = {}
  for _, bookmark in ipairs(bookmarks) do
    assert(type(bookmark) == "table" and type(bookmark.id) == "string"
      and type(bookmark.title) == "string" and type(bookmark.body) == "string", "Invalid bookmark data")
    local excerpt = bookmark.body:match("([^\n]+)") or "(blank bookmark)"
    excerpt = excerpt:gsub("[%c]", " "):gsub("%s+", " ")
    lines[#lines + 1] = vim.fn.strcharpart(bookmark.title, 0, 48) .. "  " .. vim.fn.strcharpart(excerpt, 0, 88)
    rows[#lines] = bookmark
  end
  if #bookmarks == 0 then lines[#lines + 1] = "No bookmarks yet. Press a to create one." end
  return lines, rows
end

function M.open(target, store, services)
  assert(type(store) == "table" and type(store.list) == "function", "Bookmark store is unavailable")
  services = services or {}
  local win = vim.api.nvim_get_current_win()
  local buffer = scratch({})
  local bookmarks, rows = {}, {}
  local panel = { buffer = buffer }

  local function render(selected_id)
    bookmarks = store.list()
    assert(type(bookmarks) == "table", "Bookmark store returned an invalid list")
    local lines
    lines, rows = bookmark_rows(bookmarks)
    vim.bo[buffer].modifiable = true
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
    vim.bo[buffer].modifiable = false
    vim.api.nvim_win_set_buf(win, buffer)
    vim.wo[win].wrap = false
    vim.wo[win].number = false
    vim.wo[win].cursorline = true
    vim.wo[win].winbar = "Bookmarks %<· a add · e edit · x x remove"
    vim.wo[win].statusline = " Rex Bookmarks · " .. #bookmarks .. (#bookmarks == 1 and " item" or " items") .. " · %l/%L "
    local row = 3
    if selected_id then
      for index, bookmark in ipairs(bookmarks) do
        if bookmark.id == selected_id then row = index + 2; break end
      end
    end
    vim.api.nvim_win_set_cursor(win, { math.min(row, #lines), 0 })
    vim.api.nvim_set_current_win(win)
  end

  local function restore_list(bookmark_id)
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(buffer) then
      render(bookmark_id)
    end
  end

  local function edit(bookmark, on_cancel, on_saved)
    local default = bookmark and bookmark.title or ""
    local title
    while true do
      local entered = vim.fn.input("Bookmark title: ", default)
      if entered == "" then return end
      local message
      title, message = valid_title(entered)
      if title then break end
      notify(message)
      default = entered
    end
    local editor = scratch(bookmark and vim.split(bookmark.body, "\n", { plain = true }) or { "" })
    vim.bo[editor].modifiable = true
    vim.bo[editor].modified = false
    vim.api.nvim_win_set_buf(win, editor)
    vim.wo[win].wrap = true
    vim.wo[win].number = true
    vim.wo[win].cursorline = true
    vim.wo[win].winbar = title:gsub("%%", "%%%%") .. " %<· edit bookmark"
    vim.wo[win].statusline = " Rex Bookmarks · Enter save · Shift+Enter newline · q cancel "

    local function close_editor()
      if vim.api.nvim_buf_is_valid(editor) then vim.api.nvim_buf_delete(editor, { force = true }) end
    end
    local function save()
      local body = table.concat(vim.api.nvim_buf_get_lines(editor, 0, -1, false), "\n")
      local ok, err = pcall(function()
        if bookmark then
          store.update(bookmark.id, title, body, bookmark.revision)
        else
          store.create(title, body)
        end
      end)
      if not ok then notify(err); return end
      vim.cmd.stopinsert()
      vim.bo[editor].modified = false
      close_editor()
      if on_saved then on_saved() end
      restore_list(bookmark and bookmark.id)
    end
    local function cancel()
      if vim.bo[editor].modified
        and vim.fn.confirm("Discard bookmark edits?", "&Keep editing\n&Discard", 1) ~= 2 then return end
      vim.cmd.stopinsert()
      close_editor()
      if on_cancel then on_cancel() else restore_list(bookmark and bookmark.id) end
    end
    mapping(editor, { "n", "i" }, "<CR>", guarded(save))
    mapping(editor, "i", "<S-CR>", "<CR>")
    mapping(editor, "n", "q", guarded(cancel))
    vim.api.nvim_create_autocmd("QuitPre", { buffer = editor, callback = function()
      if vim.bo[editor].modified
        and vim.fn.confirm("Discard bookmark edits?", "&Keep editing\n&Discard", 1) ~= 2 then
        error("Bookmark editing kept open", 0)
      end
    end })
    vim.cmd.startinsert()
    return editor
  end

  local function view(bookmark)
    local detail = scratch(vim.split(bookmark.body, "\n", { plain = true }))
    local function show_detail()
      if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(detail) then return end
      vim.api.nvim_win_set_buf(win, detail)
      vim.wo[win].wrap = true
      vim.wo[win].number = true
      vim.wo[win].cursorline = true
      vim.wo[win].winbar = bookmark.title:gsub("%%", "%%%%") .. " %<· bookmark"
      vim.wo[win].statusline = " Rex Bookmarks · y copy · e edit · q/Esc back "
    end
    local function close_detail()
      if vim.api.nvim_buf_is_valid(detail) then vim.api.nvim_buf_delete(detail, { force = true }) end
    end
    local function back()
      close_detail()
      restore_list(bookmark.id)
    end
    show_detail()
    mapping(detail, "n", "q", back)
    mapping(detail, "n", "<Esc>", back)
    mapping(detail, "n", "e", guarded(function() edit(bookmark, show_detail, close_detail) end))
    mapping(detail, "n", "y", guarded(function()
      assert(target.clipboard ~= false and services.copy, "Clipboard copy is unavailable on this client")
      services.copy(bookmark.body)
      vim.notify("Copied bookmark", vim.log.levels.INFO, { title = "Rex Bookmarks" })
    end))
    return detail
  end

  mapping(buffer, "n", "<CR>", guarded(function()
    local bookmark = rows[vim.api.nvim_win_get_cursor(win)[1]]
    assert(bookmark, "Select a bookmark first")
    panel.detail = view(bookmark)
  end))
  mapping(buffer, "n", "a", guarded(function() edit(nil) end))
  mapping(buffer, "n", "e", guarded(function()
    local bookmark = rows[vim.api.nvim_win_get_cursor(win)[1]]
    assert(bookmark, "Select a bookmark first")
    edit(bookmark)
  end))
  mapping(buffer, "n", "x", guarded(function()
    local bookmark = rows[vim.api.nvim_win_get_cursor(win)[1]]
    assert(bookmark, "Select a bookmark first")
    vim.cmd.redraw()
    vim.api.nvim_echo({ { "Remove bookmark [" .. bookmark.title .. "]? x confirm · q/Esc cancel", "Question" } }, false, {})
    local key = vim.fn.getcharstr()
    vim.api.nvim_echo({}, false, {})
    if key ~= "x" then return end
    store.delete(bookmark.id, bookmark.revision)
    render()
  end))
  mapping(buffer, "n", "q", function()
    if services.quit then services.quit() else vim.cmd("qa!") end
  end)
  mapping(buffer, "n", "<Esc>", function()
    if services.quit then services.quit() else vim.cmd("qa!") end
  end)

  panel.refresh = render
  render()
  return panel
end

function M.start(target)
  local store_script = directory .. "../integrations/bookmark_store.py"
  local function request(value)
    local result = vim.system({ "python3", store_script }, {
      stdin = vim.json.encode(value), text = true, timeout = 5000,
    }):wait()
    assert(result.code == 0, "Bookmark storage failed. " .. (result.stderr or ""))
    return vim.json.decode(result.stdout)
  end
  local store = {
    list = function() return request({ op = "list" }).bookmarks end,
    create = function(title, body) return request({ op = "create", title = title, body = body }).bookmarks end,
    update = function(id, title, body, expected_revision)
      return request({ op = "update", id = id, title = title, body = body,
        expected_revision = expected_revision }).bookmarks
    end,
    delete = function(id, expected_revision)
      return request({ op = "delete", id = id, expected_revision = expected_revision }).bookmarks
    end,
  }
  local services = {
    quit = function() vim.cmd("qa!") end,
    copy = function(payload)
      assert(target.clipboard ~= false, "Clipboard copy is unavailable on this client")
      local result = vim.system({ "/usr/bin/pbcopy" }, { stdin = payload, timeout = 3000 }):wait()
      assert(result.code == 0, "Clipboard failed; bookmark remains saved")
    end,
  }
  return M.open(target, store, services)
end

return M
