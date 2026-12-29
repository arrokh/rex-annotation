-- Shared, local bookmarks UI. Tab 1 contacts the agent only to send a bookmark; tab 2
-- reads your typed messages through services.messages each time you show it.
local source = debug.getinfo(1, "S").source:sub(2)
local directory = assert(source:match("^(.*[/\\])"), "Missing bookmarks view directory")
local core = dofile(directory .. "annotate_core.lua")
local table_view = dofile(directory .. "annotate_table.lua")
local keys = dofile(directory .. "annotate_keys.lua")
local M = { keys = keys }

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

local function escape_bar(value)
  return (tostring(value):gsub("[%c]", " "):gsub("%%", "%%%%"))
end

-- A one-line title from the message's first non-blank line, which valid_title accepts.
local function default_title(text)
  local line = text:match("([^\n]*%S[^\n]*)") or ""
  line = line:gsub("[%c]", " "):gsub("%s+", " ")
  return vim.fn.strcharpart(trim_title(line), 0, 80)
end

-- Row 1 of both lists holds the keyboard hints; see show().
local function status_help(view, entries)
  return " Rex Bookmarks · " .. table.concat(keys.hints(view, entries), " · "):gsub("%%", "%%%%") .. " "
end
local function bookmark_hints()
  local remove, confirm = keys.name("bookmarks", "remove"), keys.name("dialog", "remove")
  return keys.hints("bookmarks", { "j/k move", { "select", "select" }, { "open", "view" }, { "send", "send" },
    { "add", "add" }, { "edit", "edit" },
    -- "xx", or "Ctrl+X,x".
    remove and confirm and remove .. (#remove .. #confirm == "11" and "" or ",") .. confirm .. " remove" or false,
    { { "move_up", "move_down" }, "reorder" }, { "show_messages", "messages" }, "/ search",
    { { "close", "clear" }, "close" } })
end
local function message_hints()
  return keys.hints("bookmarks", { "j/k move", { "open", "save as bookmark" }, { "show_bookmarks", "bookmark" },
    "/ search", { { "close", "clear" }, "close" } })
end
local mark_namespace = vim.api.nvim_create_namespace("rex-bookmarks-selected")
local message_columns = { { width = 6, align = "right" } }

local function age_label(timestamp)
  local age = core.relative_time(timestamp)
  return age == "?" and "" or age -- Leave an unknown time out.
end

local function message_rows(source)
  local lines = { "", "" }
  local rows = {}
  if source.error then
    lines[#lines + 1] = source.error
    return lines, rows, 0
  end
  local count = 0
  for index = #source.messages, 1, -1 do -- Newest first, like the reply list.
    local message = source.messages[index]
    if type(message) == "table" and type(message.text) == "string" and message.text:find("%S") then
      local excerpt = default_title(message.text)
      lines[#lines + 1] = table_view.row(message_columns, { age_label(message.timestamp),
        (message.truncated and "[cut] " or "") .. excerpt })
      rows[#lines] = message
      count = count + 1
    end
  end
  if count == 0 then
    lines[#lines + 1] = "No messages from you in this conversation yet."
  else
    lines[2] = table_view.row(message_columns, { "Time", "Message" })
  end
  return lines, rows, count
end

-- The title column fits the longest title, up to about a third of the window.
local function bookmark_columns(bookmarks, width)
  local longest = #"Title"
  for _, bookmark in ipairs(bookmarks) do
    assert(type(bookmark) == "table" and type(bookmark.id) == "string"
      and type(bookmark.title) == "string" and type(bookmark.body) == "string", "Invalid bookmark data")
    longest = math.max(longest, vim.api.nvim_strwidth(bookmark.title))
  end
  local limit = math.max(12, math.min(48, math.floor(width * 0.35)))
  return { { width = 6, align = "right" }, { width = math.min(longest, limit) } }
end

local function bookmark_rows(bookmarks, columns)
  local lines = { "", "" }
  local rows = {}
  for _, bookmark in ipairs(bookmarks) do
    local excerpt = bookmark.body:match("([^\n]+)") or "(blank bookmark)"
    excerpt = excerpt:gsub("[%c]", " "):gsub("%s+", " ")
    lines[#lines + 1] = table_view.row(columns, { age_label(bookmark.updated_at), bookmark.title,
      vim.fn.strcharpart(excerpt, 0, 200) })
    rows[#lines] = bookmark
  end
  if #bookmarks == 0 then
    lines[#lines + 1] = "No bookmarks yet. " .. keys.press("bookmarks", "add") .. " to create one."
  else
    lines[2] = table_view.row(columns, { "Edited", "Title", "Text" })
  end
  return lines, rows
end

function M.open(target, store, services)
  assert(type(store) == "table" and type(store.list) == "function", "Bookmark store is unavailable")
  services = services or {}
  local win = vim.api.nvim_get_current_win()
  local buffer = scratch({})
  local bookmarks, rows = {}, {}
  local panel = { buffer = buffer }
  local state = { tab = "bookmarks", message_row = 3 }
  local source, message_list = nil, {}
  local marked = {} -- Selected bookmarks by ID, so a refresh or another tab keeps them.

  -- The selected bookmarks, from the top of the list to the bottom.
  local function selection()
    return vim.tbl_filter(function(bookmark) return marked[bookmark.id] end, bookmarks)
  end

  local function show(lines, columns, hints)
    table_view.clear_hints(buffer)
    vim.api.nvim_buf_clear_namespace(buffer, mark_namespace, 0, -1)
    vim.bo[buffer].modifiable = true
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
    vim.bo[buffer].modifiable = false
    if columns then table_view.decorate(buffer, columns, 2, #lines, lines[2] ~= "" and 2 or nil) end
    vim.api.nvim_win_set_buf(win, buffer)
    table_view.window(win)
    if hints then table_view.set_hints(buffer, win, hints) end
  end

  local function draw_selection()
    vim.api.nvim_buf_clear_namespace(buffer, mark_namespace, 0, -1)
    for row, bookmark in pairs(rows) do
      if marked[bookmark.id] then
        vim.api.nvim_buf_set_extmark(buffer, mark_namespace, row - 1, 0,
          { line_hl_group = "Visual", virt_text = { { "●", "RexHintKey" } }, virt_text_pos = "overlay" })
      end
    end
    local count = #selection()
    vim.wo[win].statusline = " Rex Bookmarks · " .. #bookmarks .. (#bookmarks == 1 and " item" or " items")
      .. (count > 0 and " · " .. count .. " selected" or "") .. " · %l/%L "
  end

  local function show_bookmarks()
    local columns = bookmark_columns(bookmarks, vim.api.nvim_win_get_width(win))
    local lines
    lines, rows = bookmark_rows(bookmarks, columns)
    show(lines, columns, bookmark_hints())
    draw_selection()
    return lines
  end

  -- Read every time, so new messages and a changed conversation or folder appear.
  local function read_messages()
    if not services.messages then
      source = { error = "No coding agent in this pane. Open bookmarks from an agent pane to list your messages." }
      return
    end
    -- A long conversation can take a moment. Say so in the header too: the old
    -- one describes the other tab or the previous read.
    local folder = source and source.folder or services.folder
    vim.wo[win].winbar = "Messages %<" .. (type(folder) == "string" and " · " .. escape_bar(folder) or "") .. " · reading…"
    if state.tab ~= "messages" then
      show(table_view.loading_lines(win, message_hints(), table_view.row(message_columns, { "Time", "Message" }),
        "Reading your messages…"), message_columns, message_hints())
      vim.wo[win].cursorline = false
    end
    vim.wo[win].statusline = " Rex Bookmarks · reading your messages… "
    vim.cmd.redraw()
    state.busy = true
    local ok, result = pcall(services.messages)
    state.busy = false
    if not ok then
      source = { error = "Could not read your messages: " .. tostring(result):gsub("\n.*", "") }
    elseif type(result) ~= "table" or type(result.messages) ~= "table" then
      source = { error = "Could not read your messages: the agent returned no list." }
    else
      source = result
    end
  end

  local function render_messages(selected_id)
    local lines, count
    bookmarks, rows = {}, {} -- No key may act on a bookmark that is not on screen.
    lines, message_list, count = message_rows(source)
    show(lines, message_columns, message_hints())
    local folder = type(source.folder) == "string" and source.folder ~= "" and (" · " .. escape_bar(source.folder)) or ""
    vim.wo[win].winbar = "Messages %<" .. folder
    vim.wo[win].statusline = " Rex Bookmarks · "
      .. (type(source.agent) == "string" and (escape_bar(source.agent) .. " · ") or "")
      .. count .. (count == 1 and " message" or " messages")
      .. (source.truncated == true and " · older messages not shown" or "") .. " · %l/%L "
    for row, message in pairs(message_list) do
      if selected_id and message.id == selected_id then state.message_row = row; break end
    end
    vim.api.nvim_win_set_cursor(win, { math.min(state.message_row, #lines), 0 })
  end

  local function render(selected_id)
    if state.tab == "messages" then
      render_messages(selected_id)
      vim.api.nvim_set_current_win(win)
      return
    end
    vim.wo[win].winbar = "Bookmark"
    local waited = false
    local ok, result = pcall(store.list, function()
      if vim.api.nvim_win_get_buf(win) == buffer then return end -- Keep a list that is already shown.
      waited = true
      local columns = bookmark_columns({}, vim.api.nvim_win_get_width(win))
      show(table_view.loading_lines(win, bookmark_hints(), table_view.row(columns, { "Edited", "Title", "Text" }),
        "Reading your bookmarks…"), columns, bookmark_hints())
      vim.wo[win].cursorline = false
      vim.wo[win].winbar = "Bookmark"
      vim.wo[win].statusline = " Rex Bookmarks · reading… "
      vim.cmd.redraw()
    end)
    if not ok then
      if waited or #bookmarks == 0 then -- Do not leave the loading text, your messages, or rows nobody can see.
        bookmarks, rows = {}, {}
        show({ "", "", "Could not read the bookmarks. " .. keys.press("bookmarks", "show_bookmarks")
          .. " to try again." }, nil, bookmark_hints())
        vim.wo[win].statusline = " Rex Bookmarks "
      end
      error(result, 0)
    end
    bookmarks = result
    assert(type(bookmarks) == "table", "Bookmark store returned an invalid list")
    local kept = {}
    for _, bookmark in ipairs(bookmarks) do kept[bookmark.id] = marked[bookmark.id] end
    marked = kept -- Another panel may have removed some.
    local lines = show_bookmarks()
    vim.wo[win].winbar = "Bookmark"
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

  -- Paste bookmark text into the agent this panel was opened from, and submit it.
  local function send(text)
    vim.wo[win].statusline = " Rex Bookmarks · sending… "
    vim.cmd.redraw()
    state.busy = true
    local ok, err = pcall(function()
      assert(services.send, "Send is unavailable; copy the bookmark instead")
      services.send(text)
    end)
    state.busy = false
    if ok then
      if services.quit then services.quit() else vim.cmd("qa!") end
      return
    end
    -- Keep the reason in view: the paste may already have arrived. A narrow pane cuts its end.
    vim.wo[win].statusline = " Rex Bookmarks · "
      .. escape_bar((tostring(err):gsub("\n.*", ""):gsub("^.-%.lua:%d+: ", ""))) .. "%<"
  end

  -- seed prefills a new bookmark, such as one of your messages.
  local function edit(bookmark, on_cancel, on_saved, seed)
    local default = bookmark and bookmark.title or seed and seed.title or ""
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
    local body = bookmark and bookmark.body or seed and seed.body
    local editor = scratch(body and vim.split(body, "\n", { plain = true }) or { "" })
    vim.bo[editor].modifiable = true
    vim.bo[editor].modified = false
    vim.api.nvim_win_set_buf(win, editor)
    vim.wo[win].wrap = true
    vim.wo[win].number = true
    vim.wo[win].cursorline = true
    vim.wo[win].winbar = title:gsub("%%", "%%%%") .. " %<· edit bookmark"
    vim.wo[win].statusline = status_help("bookmark_editor", { { "save", "save" }, { "newline", "newline" }, { "cancel", "cancel" } })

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
        and not keys.discard("Discard bookmark edits?") then return end
      vim.cmd.stopinsert()
      close_editor()
      if on_cancel then on_cancel() else restore_list(bookmark and bookmark.id) end
    end
    keys.map(editor, { "n", "i" }, "bookmark_editor", "save", guarded(save))
    keys.map(editor, "i", "bookmark_editor", "newline", "<CR>")
    keys.map(editor, "n", "bookmark_editor", "cancel", guarded(cancel))
    vim.api.nvim_create_autocmd("QuitPre", { buffer = editor, callback = function()
      if vim.bo[editor].modified
        and not keys.discard("Discard bookmark edits?") then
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
      vim.wo[win].statusline = status_help("bookmark",
        { { "send", "send" }, { "copy", "copy" }, { "edit", "edit" }, { "back", "back" } })
    end
    local function close_detail()
      if vim.api.nvim_buf_is_valid(detail) then vim.api.nvim_buf_delete(detail, { force = true }) end
    end
    local back = guarded(function()
      close_detail()
      restore_list(bookmark.id)
    end)
    show_detail()
    keys.map(detail, "n", "bookmark", "back", back)
    keys.map(detail, "n", "bookmark", "edit", guarded(function() edit(bookmark, show_detail, close_detail) end))
    keys.map(detail, "n", "bookmark", "send", guarded(function() send(bookmark.body) end))
    keys.map(detail, "n", "bookmark", "copy", guarded(function()
      assert(target.clipboard ~= false and services.copy, "Clipboard copy is unavailable on this client")
      services.copy(bookmark.body)
      vim.notify("Copied bookmark", vim.log.levels.INFO, { title = "Rex Bookmarks" })
    end))
    return detail
  end

  local function only_bookmarks()
    assert(state.tab == "bookmarks", keys.press("bookmarks", "show_bookmarks") .. " to edit or remove bookmarks")
  end
  keys.map(buffer, "n", "bookmarks", "open", guarded(function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    if state.tab == "messages" then
      local message = message_list[row]
      assert(message, "Select one of your messages first")
      state.message_row = row
      edit(nil, nil, function()
        vim.notify("Saved as bookmark", vim.log.levels.INFO, { title = "Rex Bookmarks" })
      end, { title = default_title(message.text), body = message.text })
      return
    end
    local bookmark = rows[row]
    assert(bookmark, "Select a bookmark first")
    panel.detail = view(bookmark)
  end))
  -- What a list action works on: the selected bookmarks, or else the one under the cursor.
  local function targets()
    local selected = selection()
    if #selected > 0 then return selected end
    local bookmark = rows[vim.api.nvim_win_get_cursor(win)[1]]
    assert(bookmark, "Select a bookmark first")
    return { bookmark }
  end
  local function send_targets()
    assert(state.tab == "bookmarks", keys.press("bookmarks", "open") .. " to save this message as a bookmark before you send it")
    local texts = vim.tbl_map(function(bookmark) return bookmark.body end, targets())
    send(table.concat(texts, "\n\n")) -- One message, in list order.
  end
  local function toggle()
    only_bookmarks()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local bookmark = assert(rows[row], "Select a bookmark first")
    marked[bookmark.id] = not marked[bookmark.id] or nil
    draw_selection()
    if rows[row + 1] then vim.api.nvim_win_set_cursor(win, { row + 1, 0 }) end
  end
  -- Leave visual mode and select its rows. toggles: unselect them if all were selected already.
  local function select_range(toggles)
    local first, last = vim.fn.line("v"), vim.fn.line(".")
    vim.cmd.normal({ bang = true, args = { vim.keycode("<Esc>") } })
    only_bookmarks()
    local range, all = {}, true
    for row = math.min(first, last), math.max(first, last) do
      local bookmark = rows[row]
      if bookmark then
        range[#range + 1] = bookmark
        all = all and marked[bookmark.id] == true
      end
    end
    assert(#range > 0, "Select a bookmark first")
    for _, bookmark in ipairs(range) do marked[bookmark.id] = not (toggles and all) or nil end
    draw_selection()
  end
  -- Move the selected bookmarks, or the one under the cursor, one place. The cursor stays on its bookmark.
  local function move_targets(direction)
    local ids = vim.tbl_map(function(bookmark) return bookmark.id end, targets())
    local current = rows[vim.api.nvim_win_get_cursor(win)[1]]
    store.move(ids, direction)
    render(current and current.id)
  end
  for direction, scroll in pairs({ up = "<C-u>", down = "<C-d>" }) do
    keys.map(buffer, "n", "bookmarks", "move_" .. direction, guarded(function()
      if state.tab == "bookmarks" then move_targets(direction); return end
      vim.cmd.normal({ bang = true, args = { vim.keycode(scroll) } }) -- Your messages stay in time order.
    end))
    keys.map(buffer, "x", "bookmarks", "move_" .. direction, guarded(function() select_range(); move_targets(direction) end))
  end
  keys.map(buffer, "n", "bookmarks", "select", guarded(toggle))
  keys.map(buffer, "x", "bookmarks", "select", guarded(function() select_range(true) end))
  keys.map(buffer, "n", "bookmarks", "send", guarded(send_targets))
  keys.map(buffer, "x", "bookmarks", "send", guarded(function() select_range(); send_targets() end))
  keys.map(buffer, "n", "bookmarks", "show_bookmarks", guarded(function()
    state.tab = "bookmarks"
    render()
  end))
  local function show_messages()
    state.message_row = state.tab == "messages" and vim.api.nvim_win_get_cursor(win)[1] or 3
    local selected = state.tab == "messages" and message_list[state.message_row]
    read_messages()
    state.tab = "messages"
    render(selected and selected.id)
  end
  keys.map(buffer, "n", "bookmarks", "show_messages", guarded(show_messages))
  -- The shortcut brings back a panel that is still open, so its lists can be old by then.
  vim.api.nvim_create_autocmd("FocusGained", { buffer = buffer, callback = guarded(function()
    -- Focus events also arrive while a read or Send waits for its process.
    if state.busy or vim.api.nvim_get_mode().mode ~= "n" or vim.api.nvim_get_current_win() ~= win then return end
    if state.tab == "messages" then show_messages(); return end
    local selected = rows[vim.api.nvim_win_get_cursor(win)[1]]
    render(selected and selected.id)
  end) })
  -- Refit the hints and the title column.
  local resize = vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, { callback = guarded(function()
    if state.busy or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buffer then return end
    if state.tab == "messages" then table_view.set_hints(buffer, win, message_hints()); return end
    local cursor = vim.api.nvim_win_get_cursor(win)
    show_bookmarks()
    vim.api.nvim_win_set_cursor(win, cursor)
  end) })
  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, { buffer = buffer, once = true, callback = function()
    pcall(vim.api.nvim_del_autocmd, resize)
  end })
  keys.map(buffer, "n", "bookmarks", "add", guarded(function() edit(nil) end))
  keys.map(buffer, "n", "bookmarks", "edit", guarded(function()
    only_bookmarks()
    local bookmark = rows[vim.api.nvim_win_get_cursor(win)[1]]
    assert(bookmark, "Select a bookmark first")
    edit(bookmark)
  end))
  local function remove_targets()
    only_bookmarks()
    local chosen = targets()
    local what = #chosen == 1 and "bookmark [" .. chosen[1].title .. "]" or #chosen .. " selected bookmarks"
    if not keys.confirm_removal(what) then return end
    if #chosen == 1 then
      store.delete(chosen[1].id, chosen[1].revision)
    else
      store.delete_many(chosen)
    end
    render()
  end
  keys.map(buffer, "n", "bookmarks", "remove", guarded(remove_targets))
  keys.map(buffer, "x", "bookmarks", "remove", guarded(function() select_range(); remove_targets() end))
  keys.map(buffer, "n", "bookmarks", "close", function()
    if services.quit then services.quit() else vim.cmd("qa!") end
  end)
  keys.map(buffer, "n", "bookmarks", "clear", function()
    if state.tab == "bookmarks" and next(marked) then
      marked = {}
      draw_selection()
      return
    end
    if services.quit then services.quit() else vim.cmd("qa!") end
  end)

  panel.refresh = render
  render()
  return panel
end

-- Read the saved bookmarks without starting Python, or return nil. It is only a shortcut:
-- bookmark_store.py makes the same checks, so it repairs or reports whatever looks unusual here.
-- It replaces the file on every change, so a read without its lock still gets a whole file.
function M.read_saved()
  local uv = vim.uv
  local home = vim.env.XDG_DATA_HOME
  if not home or home == "" then home = (vim.env.HOME or "") .. "/.local/share" end
  if home:sub(1, 1) ~= "/" then return nil end
  local path = home .. "/rex-annotation/bookmarks.json"
  local folder, info = uv.fs_lstat(home .. "/rex-annotation"), uv.fs_lstat(path)
  if not folder or folder.type ~= "directory" or folder.uid ~= uv.getuid() or folder.mode % 4096 ~= 448 -- 0700
    or not info or info.type ~= "file" or info.uid ~= uv.getuid() or info.mode % 4096 ~= 384 -- 0600
    or info.size > 16 * 1024 * 1024 then return nil end
  local fd = uv.fs_open(path, "r", 0)
  if not fd then return nil end
  local opened = uv.fs_fstat(fd)
  local text = opened and opened.ino == info.ino and opened.dev == info.dev and uv.fs_read(fd, opened.size, 0)
  uv.fs_close(fd)
  if not text or #text ~= opened.size then return nil end
  local ok, document = pcall(vim.json.decode, text)
  if not ok or type(document) ~= "table" or document.version ~= 1 or type(document.bookmarks) ~= "table"
    or not vim.islist(document.bookmarks) then return nil end
  local function clean(value, control)
    return type(value) == "string" and trim_title(value) ~= "" and not value:find(control)
  end
  local function time(value)
    return type(value) == "string" and value:find("^%d%d%d%d%-[01]%d%-[0-3]%dT[0-2]%d:[0-5]%d:[0-5]%d%.%d%d%dZ$")
  end
  local hex = "%x"
  local uuid = "^" .. table.concat({ hex:rep(8), hex:rep(4), hex:rep(4), hex:rep(4), hex:rep(12) }, "%-") .. "$"
  local ids = {}
  for _, item in ipairs(document.bookmarks) do
    if type(item) ~= "table" or vim.tbl_count(item) ~= 6
      or type(item.id) ~= "string" or not item.id:find(uuid) or item.id:find("%u") or ids[item.id]
      or not clean(item.title, "[%z\1-\31\127]") or trim_title(item.title) ~= item.title
      or not clean(item.body, "[%z\1-\8\11-\31\127]")
      or not time(item.created_at) or not time(item.updated_at)
      or type(item.revision) ~= "number" or item.revision < 1 or item.revision % 1 ~= 0 then return nil end
    ids[item.id] = true
  end
  local place = {}
  if document.order ~= nil then
    if type(document.order) ~= "table" or not vim.islist(document.order) then return nil end
    for index, id in ipairs(document.order) do
      if type(id) ~= "string" or place[id] then return nil end
      place[id] = index
    end
  end
  table.sort(document.bookmarks, function(left, right)
    local first, second = place[left.id] or 0, place[right.id] or 0
    if first ~= second then return first < second end
    for _, key in ipairs({ "updated_at", "created_at", "id" }) do
      if left[key] ~= right[key] then return left[key] > right[key] end
    end
    return false
  end)
  return document.bookmarks
end

function M.start(target, extra)
  keys.use(target.keys)
  local store_script = directory .. "../integrations/bookmark_store.py"
  local function request(value)
    local result = vim.system({ "python3", store_script }, {
      stdin = vim.json.encode(value), text = true, timeout = 5000,
    }):wait()
    assert(result.code ~= 124, "Bookmark storage timed out. Try again.")
    assert(result.code == 0, "Bookmark storage failed. " .. (result.stderr or ""))
    return vim.json.decode(result.stdout)
  end
  -- on_wait: called if this takes a new process, before waiting for it.
  local function list(on_wait)
    local saved = M.read_saved()
    if saved then return saved end
    if on_wait then on_wait() end
    return request({ op = "list" }).bookmarks
  end
  local store = {
    list = list,
    create = function(title, body) return request({ op = "create", title = title, body = body }).bookmarks end,
    update = function(id, title, body, expected_revision)
      return request({ op = "update", id = id, title = title, body = body,
        expected_revision = expected_revision }).bookmarks
    end,
    delete = function(id, expected_revision)
      return request({ op = "delete", id = id, expected_revision = expected_revision }).bookmarks
    end,
    move = function(ids, direction) return request({ op = "move", ids = ids, direction = direction }).bookmarks end,
    -- All of them, or none.
    delete_many = function(chosen)
      return request({ op = "delete_many", items = vim.tbl_map(function(bookmark)
        return { id = bookmark.id, expected_revision = bookmark.revision }
      end, chosen) }).bookmarks
    end,
  }
  local services = {
    messages = extra and extra.messages,
    folder = extra and extra.folder,
    send = extra and extra.send,
    quit = extra and extra.quit or function() vim.cmd("qa!") end,
    copy = function(payload)
      core.copy_clipboard(target, payload, {
        unavailable_message = "Clipboard copy is unavailable on this client",
        fail_message = "Clipboard failed; bookmark remains saved",
      })
    end,
  }
  return M.open(target, store, services)
end

return M
