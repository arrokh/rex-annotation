-- A private Neovim view: reuse Vim motions/visual/search; only annotation glue lives here.
local directory = debug.getinfo(1, "S").source:sub(2):match("^(.*[/\\])")
local core = dofile(directory .. "annotate_core.lua")
local seen = dofile(directory .. "annotate_seen.lua")
local summarizer_mod = dofile(directory .. "annotate_summary.lua")
local theme = dofile(directory .. "annotate_theme.lua")
local markdown = dofile(directory .. "annotate_markdown.lua")
local table_view = dofile(directory .. "annotate_table.lua")
local keys = dofile(directory .. "annotate_keys.lua")
local M = { keys = keys }

-- A larger reply is drawn when you select it: parsing it would hold up your keys.
local DRAW_AHEAD_BYTES = 128 * 1024
local DRAW_AHEAD_IDLE_MS = 50
local DRAW_AHEAD_DETAILS = 2 -- Rows on each side of the cursor whose full view is ready to open.
local GENERAL_SHOWN = 3 -- General comments above the reply.
local defer = vim.defer_fn

-- Text and background, then their terminal color numbers. Rex may take those from its theme, light or dark, so both modes
-- use the same ones.
local annotation_palette = {
  Comment = { dark = { 0xe2eaf4, 0x374a61, 253, 23 }, light = { 0x27384e, 0xdce5ef, 253, 23 } },
  Yes = { dark = { 0xe2eee3, 0x354f42, 253, 22 }, light = { 0x294239, 0xd8e8dc, 253, 22 } },
  No = { dark = { 0xf3e5e8, 0x5a3e48, 253, 52 }, light = { 0x50313c, 0xefdde3, 253, 52 } },
}

local function annotation_highlight(comment)
  local value = vim.trim(comment):lower()
  return "RexAnnotation" .. (value == "yes" and "Yes" or value == "no" and "No" or "Comment")
end

local function scratch(lines, editable)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].undolevels = -1
  vim.bo[buf].modeline = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = editable == true
  return buf
end

-- Show a buffer that another window displayed before. Neovim would bring back the options of
-- that window; a new buffer gets the values set for this one. Do the same for a drawn buffer.
local option_names
local function window_options()
  if option_names then return option_names end
  option_names = {}
  for name, info in pairs(vim.api.nvim_get_all_options_info()) do
    -- Neovim derives 'scroll' from the window height.
    if info.scope == "win" and not info.global_local and name ~= "scroll" then
      option_names[#option_names + 1] = name
    end
  end
  return option_names
end
local function show_drawn(win, buf, options)
  vim.api.nvim_win_set_buf(win, buf)
  vim.api.nvim_win_call(win, function()
    for _, name in ipairs(window_options()) do
      local value = options[name]
      if value == nil then value = vim.api.nvim_get_option_value(name, { scope = "global" }) end
      if vim.api.nvim_get_option_value(name, { scope = "local" }) ~= value then
        vim.api.nvim_set_option_value(name, value, { scope = "local" })
      end
    end
  end)
end

local function notify(message)
  vim.notify(tostring(message), vim.log.levels.WARN, { title = "Rex Annotate" })
end

-- Setting colors redraws the whole screen, so skip it while they are in place. Neovim resets
-- Normal when the background changes.
local colored
local function set_annotation_colors()
  local background = vim.o.background
  if colored and colored.background == background
    and vim.deep_equal(colored.normal, vim.api.nvim_get_hl(0, { name = "Normal" })) then return end
  theme.apply()
  for kind, variants in pairs(annotation_palette) do
    local colors = variants[background]
    vim.api.nvim_set_hl(0, "RexAnnotation" .. kind, {
      fg = colors[1], bg = colors[2], ctermfg = colors[3], ctermbg = colors[4],
    })
  end
  colored = { background = background, normal = vim.api.nvim_get_hl(0, { name = "Normal" }) }
end

local function apply_wrap_options(target_win, enabled)
  vim.wo[target_win].wrap = enabled
  vim.wo[target_win].linebreak = true
  vim.wo[target_win].breakindent = true
  vim.wo[target_win].breakindentopt = "list:-1"
  vim.wo[target_win].smoothscroll = true
end

local function reply_window(win)
  apply_wrap_options(win, true)
  vim.wo[win].number = true
  vim.wo[win].cursorline = true
end

local function preview_window(win)
  apply_wrap_options(win, true)
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].cursorline = false
  vim.wo[win].statusline = " "
end

-- The help bar above a reply: its text lines, the title line count, and the hint chunks.
local function reply_help(title, width, has_list)
  local help = table_view.wrap_cells(title, width)
  local actions = keys.hints("reply", { "v/V select", { "comment", "note" }, { "general", "general" },
    { { "yes", "no" }, "Yes/No" }, { { "next_heading", "previous_heading" }, "headings" },
    { { "next_note", "previous_note" }, "notes" }, { { "search_next", "search_previous" }, "search" },
    { "edit", "edit" }, { "remove", "remove" }, { "manage", "manage" }, { "preview", "preview" }, { "copy", "copy" },
    { "insert", "insert" }, { "send", "send" }, { "wrap", "wrap" } })
  if has_list then vim.list_extend(actions, keys.hints("reply", { { "list", "list" } })) end
  vim.list_extend(actions, keys.hints("reply", { { "close", "close" } }))
  local title_lines, hints = #help, table_view.hint_lines(actions, width)
  for _, chunks in ipairs(hints) do help[#help + 1] = table_view.chunk_text(chunks) end
  return help, title_lines, hints
end

-- The help bar in a split of its own: winbar truncates long detail titles and cannot reflow.
local header_ns = vim.api.nvim_create_namespace("rex-annotate-header")
local function open_header(win)
  local header = scratch({ "" })
  local header_win = vim.api.nvim_open_win(header, false, { split = "above", win = win, height = 1 })
  vim.wo[header_win].winbar = ""
  vim.wo[header_win].statusline = " "
  vim.wo[header_win].cursorline = false
  vim.wo[header_win].number = false
  vim.wo[header_win].winhighlight = "Normal:RexAnnotateHeader,EndOfBuffer:RexAnnotateHeader"
  vim.wo[header_win].relativenumber = false
  vim.wo[header_win].wrap = false
  vim.wo[header_win].winfixheight = true
  return header, header_win
end

local function draw_header(header, header_win, win, help, title_lines, hints)
  vim.bo[header].modifiable = true
  vim.api.nvim_buf_set_lines(header, 0, -1, false, help)
  vim.bo[header].modifiable = false
  vim.api.nvim_buf_clear_namespace(header, header_ns, 0, -1)
  if #help > 0 and #help[1] > 0 then
    vim.api.nvim_buf_set_extmark(header, header_ns, 0, 0, {
      end_col = #help[1], hl_group = "RexAnnotateHeaderTitle",
    })
  end
  for index, chunks in ipairs(hints) do
    table_view.mark_chunks(header, header_ns, title_lines + index - 1, chunks)
  end
  local available = vim.api.nvim_win_get_height(win) + vim.api.nvim_win_get_height(header_win)
  local height = math.min(#help, math.max(1, available - 3))
  if vim.api.nvim_win_get_height(header_win) ~= height then vim.api.nvim_win_set_height(header_win, height) end
  vim.api.nvim_win_set_cursor(header_win, { 1, 0 })
end

local function statusline_text(value)
  local escaped = tostring(value):gsub("%%", "%%%%")
  return escaped
end

local function guarded(fn)
  return function(...)
    local ok, err = pcall(fn, ...)
    if not ok then notify(err) end
  end
end

local function deliver_payload(services, kind, payload)
  assert(payload ~= "", "Add an annotation first")
  if kind == "copy" then
    assert(services.copy, "Clipboard copy is unavailable on this client")
    services.copy(payload)
  elseif kind == "send" then
    assert(services.send, "Explicit Send is unavailable; copy or insert instead")
    services.send(payload)
  else
    assert(services.insert, "Insertion is unavailable; copy instead")
    if services.insert_requires_confirmation ~= false
      and not keys.ask("Insert into the ORIGINAL pane? Ensure its agent is at an editable prompt, not a dialog.\n"
        .. "No Return will be sent. Background process changes can still race this check.", { { "cancel", "Cancel" }, { "insert", "Insert" } }) then return false end
    services.insert(payload)
  end
  return true
end

local function confirm_removal(note)
  return keys.confirm_removal("note [" .. note.id .. "]")
end

local function preview_buffer(win, payload, back, attempt)
  assert(payload ~= "", "Add an annotation first")
  local buf = scratch(vim.split(payload, "\n", { plain = true }))
  vim.api.nvim_win_set_buf(win, buf)
  local function close()
    back()
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  keys.map(buf, "n", "preview", "back", close)
  for _, kind in ipairs({ "copy", "insert", "send" }) do
    keys.map(buf, "n", "preview", kind, function() attempt(kind) end)
  end
  return buf
end

-- drawn: optional { buf, options } from M.pick_replies, already rendered for this window.
function M.open(snapshot, target, services, source_title, on_back, reply_drafts, reply_index, drawn)
  vim.o.modeline = false
  vim.o.shada = ""
  vim.o.backup = false
  vim.o.writebackup = false
  vim.o.clipboard = ""
  vim.o.mouse = ""
  set_annotation_colors()
  local lines = vim.split(snapshot, "\n", { plain = true })
  local source = drawn and drawn.buf or scratch(lines)
  local win = vim.api.nvim_get_current_win()
  if drawn then show_drawn(win, source, drawn.options) else vim.api.nvim_win_set_buf(win, source) end
  local header, header_win = open_header(win)
  reply_window(win)
  if drawn then
    if target.render_markdown then markdown.refresh_rich(source, target.render_markdown) end
  elseif on_back then
    local used_rich = false
    if target and target.render_markdown then
      used_rich = markdown.apply_rich(source, lines, target.render_markdown)
    else
      markdown.apply(source, lines)
    end
    if not used_rich then
      vim.wo[win].conceallevel = 0
    elseif #snapshot <= DRAW_AHEAD_BYTES then
      defer(function() markdown.parse_ahead(source) end, DRAW_AHEAD_IDLE_MS)
    end
  end
  local ns = vim.api.nvim_create_namespace("rex-annotate")
  local draft = reply_drafts and reply_drafts.for_reply(reply_index)
    or core.draft(target.block_id, target.heading, target.strip_file_urls == true)
  local function dirty()
    if reply_drafts then return reply_drafts.dirty() end
    return draft.dirty
  end
  local session = { source = source, draft = draft, namespace = ns }
  local group = vim.api.nvim_create_augroup("rex-annotate-" .. source, { clear = true })
  vim.api.nvim_create_autocmd("OptionSet", { group = group, pattern = "background", callback = set_annotation_colors })
  local editor, editor_quote, preview, manager
  local closed = false
  local function refresh_header()
    if closed or not vim.api.nvim_win_is_valid(header_win) or not vim.api.nvim_win_is_valid(win) then return end
    local width = math.max(1, vim.api.nvim_win_get_width(header_win))
    local help, title_lines, hints
    if manager then
      help = table_view.wrap_cells("ANNOTATIONS", width)
      title_lines, hints = #help, table_view.hint_lines(keys.hints("notes",
        { "j/k move", { "edit", "edit" }, { "remove", "remove" }, { "back", "back" } }), width)
      for _, chunks in ipairs(hints) do help[#help + 1] = table_view.chunk_text(chunks) end
    else
      help, title_lines, hints = reply_help(tostring(source_title or "SNAPSHOT"), width, on_back)
      -- General comments have no line in the reply to stand next to.
      -- Only the newest, or many of them would hide the reply.
      local general = vim.tbl_filter(function(note) return note.general end, draft.notes)
      local function add(text, highlight)
        text = table_view.wrap_cells(vim.fn.strcharpart(text, 0, width), width)[1] -- Wrapping a long comment is slow.
        help[#help + 1], hints[#hints + 1] = text, { { text, highlight } }
      end
      if #general > GENERAL_SHOWN then
        local manage = keys.hints("reply", { { "manage", "manage" } })[1]
        add("+" .. #general - GENERAL_SHOWN .. " more" .. (manage and " · " .. manage or ""), "RexHintAction")
      end
      for index = math.max(1, #general - GENERAL_SHOWN + 1), #general do
        local note = general[index]
        add("[" .. note.id .. "] General  " .. note.comment:gsub("%s+", " "), annotation_highlight(note.comment))
      end
    end
    draw_header(header, header_win, win, help, title_lines, hints)
  end
  vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, { group = group, callback = refresh_header })
  local delivery_error
  local function refresh_status()
    if not vim.api.nvim_win_is_valid(win) then return end
    local wrap_state = vim.wo[win].wrap and "wrap" or "nowrap"
    local notes = reply_drafts and (#draft.notes .. " here / " .. reply_drafts.count() .. " total")
      or (#draft.notes .. " notes")
    vim.wo[win].statusline = " Rex Annotate · " .. notes .. " · "
      .. (delivery_error and statusline_text(delivery_error)
        or statusline_text(target.block_id) .. " · " .. wrap_state) .. " %=%l:%c "
  end
  local function refresh()
    vim.api.nvim_buf_clear_namespace(source, ns, 0, -1)
    for _, note in ipairs(draft.notes) do
      if note.range then
        local start_row, start_col = note.range[1] - 1, note.range[2]
        local end_row, end_col = note.range[3] - 1, note.range[4]
        local highlight = annotation_highlight(note.comment)
        vim.api.nvim_buf_set_extmark(source, ns, start_row, start_col, {
          end_row = end_row, end_col = end_col, hl_group = highlight, priority = 120,
        })
        local label_row, label_col = end_row, end_col
        if note.range.mode == "V" and end_col == 0 and end_row > start_row then
          label_row = end_row - 1
          label_col = #lines[label_row + 1]
        end
        vim.api.nvim_buf_set_extmark(source, ns, label_row, label_col, {
          virt_text = { { "  [" .. note.id .. "] " .. vim.fn.strcharpart(note.comment:gsub("\n", " "), 0, 70), highlight } },
          virt_text_pos = "eol",
        })
      end
    end
    vim.wo[win].winbar = ""
    refresh_header()
    refresh_status()
  end
  local function discard(message)
    return keys.discard(message)
  end
  function session:payload()
    if reply_drafts then return reply_drafts.format() end
    return draft:format()
  end
  function session:close(force, back_to_list)
    if closed then return true end
    if back_to_list and not on_back then return false end
    if not force and (editor or (not back_to_list and dirty()))
        and not discard("Discard unfinished annotations?") then return false end
    -- Close the help split first. Closing it later resizes and scrolls the list.
    if back_to_list and vim.api.nvim_win_is_valid(header_win) then vim.api.nvim_win_close(header_win, true) end
    if back_to_list and not on_back() then
      notify("Reply list is no longer available")
      return false
    end
    closed = true
    -- A confirmed close or successful delivery may reveal the picker before quit.
    if reply_drafts and not back_to_list then reply_drafts.mark_clean() end
    vim.api.nvim_del_augroup_by_id(group)
    if not back_to_list and vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(source) then
      vim.api.nvim_win_set_buf(win, source)
    end
    if vim.api.nvim_win_is_valid(header_win) then vim.api.nvim_win_close(header_win, true) end
    for _, buf in ipairs({ editor or false, editor_quote or false }) do
      if buf then
        for _, float in ipairs(vim.fn.win_findbuf(buf)) do
          if vim.api.nvim_win_is_valid(float) and vim.api.nvim_win_get_config(float).relative ~= "" then
            vim.api.nvim_win_close(float, true)
          end
        end
      end
    end
    for _, buf in ipairs({ editor or false, editor_quote or false, preview or false, manager or false, header, source }) do
      if buf and vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
    end
    if not back_to_list and services.quit then services.quit() end
    return true
  end
  local function deliver(kind)
    if not deliver_payload(services, kind, session:payload()) then return end
    if kind == "copy" then
      if reply_drafts then reply_drafts.mark_clean() else draft.dirty = false end
      notify("Copied annotations")
      return
    end
    if kind == "send" then draft.notes, draft.next_id, draft.dirty = {}, 0, false end
    session:close(true)
  end
  local function attempt_delivery(kind)
    delivery_error = nil
    refresh_status()
    local ok, err = pcall(deliver, kind)
    if not ok then
      local message = tostring(err):gsub("\n.*", ""):gsub("^.-%.lua:%d+: ", "")
      if message:find("Pi is busy; wait for its editable prompt", 1, true) then
        message = "Pi busy. Notes kept; retry when idle."
      end
      delivery_error = message:gsub("[%c]", " ")
      refresh_status()
    end
  end
  local function comment(quote, initial, save, canceled)
    assert(not editor, "Finish or cancel the current comment")
    editor = scratch(vim.split(initial or "", "\n", { plain = true }), true)
    local buf = editor
    -- Unlike nofile, acwrite protects modified comments from a native :close.
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = ""
    vim.bo[buf].modified = false
    vim.o.hidden = false
    local has_quote = type(quote) == "string" and quote ~= ""
    local excerpt, quote_win
    if has_quote then
      excerpt = scratch(vim.split(quote, "\n", { plain = true }))
      editor_quote = excerpt
      vim.bo[excerpt].bufhidden = "wipe"
    end
    -- Border texts, "^Y Yes · ^N No". Insert mode comes first there, so a cancel key needs Esc before it.
    local function border(first, entries)
      return " " .. table.concat(vim.list_extend(first, keys.hints("editor", entries)), " · "):gsub("Ctrl%+", "^") .. " "
    end
    local save_help = { { "save", "save" }, { "newline", "newline" } }
    local cancel_key = keys.name("editor", "cancel")
    local scroll_key = keys.name("editor", { "quote_up", "quote_down" })
    local cancel_help = cancel_key and "Esc then " .. cancel_key .. " cancel" or false
    local function layout()
      local width = math.max(1, math.min(72, vim.o.columns - 4))
      local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))
      local common = { relative = "editor", style = "minimal", border = "rounded", width = width, col = col }
      if not has_quote then
        local height = math.max(3, math.min(10, vim.o.lines - 6))
        local row = math.max(0, math.floor((vim.o.lines - height - 2) / 2))
        return nil, vim.tbl_extend("force", common, {
          row = row,
          height = height,
          title = width >= 54 and border({ "General comment" }, save_help) or " General comment ",
          footer = border({}, { { "yes", "Yes" }, { "no", "No" }, cancel_help }),
        })
      end
      local quote_height = math.max(1, math.min(4, math.floor((vim.o.lines - 7) / 3)))
      local height = math.max(1, math.min(8, vim.o.lines - quote_height - 7))
      return vim.tbl_extend("force", common, { row = 0, height = quote_height, focusable = false,
        title = width >= 28 and scroll_key and " Quote (" .. scroll_key .. " scroll) " or " Quote " }),
        vim.tbl_extend("force", common, { row = quote_height + 2, height = height,
          title = width >= 54 and border({}, { save_help[1], save_help[2], cancel_help }) or border({}, { save_help[1] }),
          footer = border({}, { { "yes", "Yes" }, { "no", "No" } }) })
    end
    local quote_config, modal_config = layout()
    if has_quote then
      quote_win = vim.api.nvim_open_win(excerpt, false, quote_config)
      vim.wo[quote_win].wrap = true
      vim.wo[quote_win].linebreak = true
      vim.wo[quote_win].smoothscroll = true
    end
    local modal = vim.api.nvim_open_win(buf, true, modal_config)
    local resize = vim.api.nvim_create_autocmd("VimResized", { group = group, callback = function()
      if vim.api.nvim_win_is_valid(modal) then
        local quote_layout, modal_layout = layout()
        if quote_win and quote_layout and vim.api.nvim_win_is_valid(quote_win) then
          vim.api.nvim_win_set_config(quote_win, quote_layout)
        end
        vim.api.nvim_win_set_config(modal, modal_layout)
      end
    end })
    local function cleanup()
      if excerpt and editor_quote == excerpt then editor_quote = nil end
      if quote_win and vim.api.nvim_win_is_valid(quote_win) then vim.api.nvim_win_close(quote_win, true) end
      if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
    end
    vim.api.nvim_create_autocmd("WinClosed", { group = group, pattern = tostring(modal), once = true, callback = function()
      vim.api.nvim_del_autocmd(resize)
      if editor == buf then
        editor = nil
        -- Native close is still processing this window; defer buffer deletion.
        vim.schedule(cleanup)
      end
    end })
    local function finish()
      editor = nil
      vim.api.nvim_win_close(modal, true)
      cleanup()
      vim.api.nvim_set_current_win(win)
    end
    local function contents() return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
    local function submit(value)
      save(value) -- Invalid/blank content leaves this editor open.
      vim.cmd.stopinsert()
      finish()
      refresh()
    end
    keys.map(buf, { "i", "n" }, "editor", "save", guarded(function() submit(contents()) end))
    keys.map(buf, "i", "editor", "newline", "<CR>")
    keys.map(buf, { "i", "n" }, "editor", "yes", guarded(function() submit("Yes") end))
    keys.map(buf, { "i", "n" }, "editor", "no", guarded(function() submit("No") end))
    if quote_win then
      for action, scroll in pairs({ quote_up = "<C-y>", quote_down = "<C-e>" }) do
        keys.map(buf, { "i", "n" }, "editor", action, guarded(function()
          vim.api.nvim_win_call(quote_win, function()
            vim.cmd.normal({ bang = true, args = { vim.api.nvim_win_get_height(quote_win) .. vim.keycode(scroll) } })
          end)
        end))
      end
    end
    keys.map(buf, "n", "editor", "cancel", function()
      if contents() == (initial or "") or discard("Discard this comment edit?") then
        finish()
        if canceled then canceled() end
      end
    end)
    vim.cmd.startinsert()
  end
  local function comment_selection()
    local mode = vim.fn.mode()
    assert(mode == "v" or mode == "V", "Use v or V to select text first")
    local from, to = vim.fn.getpos("v"), vim.fn.getpos(".")
    local selected = vim.fn.getregion(from, to, { type = mode, exclusive = false })
    local quote = table.concat(selected, "\n")
    if from[2] > to[2] or (from[2] == to[2] and from[3] > to[3]) then from, to = to, from end
    local start_row, end_row = from[2], to[2]
    -- One-based rows, zero-based UTF-8 byte columns, end-exclusive; scoped to this snapshot.
    local start_byte = mode == "V" and 0 or (from[3] - 1)
    local end_byte = #selected[#selected] + (start_row == end_row and start_byte or 0)
    local range_end_row, range_end_byte = end_row, end_byte
    -- A linewise quote includes its hard newline when one exists in the snapshot.
    if mode == "V" and end_row < #lines then
      quote = quote .. "\n"
      range_end_row, range_end_byte = end_row + 1, 0
    end
    local range = { start_row, start_byte, range_end_row, range_end_byte, mode = mode }
    vim.cmd.normal({ args = { vim.api.nvim_replace_termcodes("<Esc>", true, false, true) }, bang = true })
    comment(quote, "", function(value) draft:add(quote, value, range) end,
      function() vim.cmd.normal({ args = { "gv" }, bang = true }) end)
  end
  local function comment_current_line(quick_note)
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local quote = lines[row]
    local range_end_row, range_end_byte = row, #quote
    if row < #lines then
      quote = quote .. "\n"
      range_end_row, range_end_byte = row + 1, 0
    end
    local function save(value)
      draft:add(quote, value, { row, 0, range_end_row, range_end_byte, mode = "V" })
    end
    if quick_note then
      save(quick_note)
      refresh()
    else
      comment(quote, "", save)
    end
  end
  local jumped
  local function before(row, col, other_row, other_col)
    return row < other_row or (row == other_row and col < other_col)
  end
  local function at_jump(cursor)
    return jumped and jumped.row == cursor[1] and jumped.col == cursor[2]
  end
  vim.api.nvim_create_autocmd("CursorMoved", { group = group, buffer = source, callback = function()
    if not at_jump(vim.api.nvim_win_get_cursor(win)) then jumped = nil end
  end })
  local function jump(direction)
    local ordered = {}
    for _, note in ipairs(draft.notes) do
      if note.range then ordered[#ordered + 1] = note end
    end
    if #ordered == 0 then notify("No anchored annotations yet"); return end
    table.sort(ordered, function(a, b)
      local ar, br = a.range, b.range
      if ar[1] == br[1] and ar[2] == br[2] then return a.id < b.id end
      return before(ar[1], ar[2], br[1], br[2])
    end)
    local cursor = vim.api.nvim_win_get_cursor(win)
    local index
    for i, note in ipairs(ordered) do
      if at_jump(cursor) and note.id == jumped.id then index = i; break end
    end
    if index then
      index = (index - 1 + direction) % #ordered + 1
    else
      for i, note in ipairs(ordered) do
        local row, col = note.range[1], note.range[2]
        if direction == 1 and before(cursor[1], cursor[2], row, col) then index = i; break end
        if direction == -1 and before(row, col, cursor[1], cursor[2]) then index = i end
      end
      index = index or (direction == 1 and 1 or #ordered)
    end
    local note = ordered[index]
    vim.api.nvim_win_set_cursor(win, { note.range[1], note.range[2] })
    cursor = vim.api.nvim_win_get_cursor(win)
    jumped = { id = note.id, row = cursor[1], col = cursor[2] }
  end
  local function edit_note(note, updated, owner)
    comment(note.quote, note.comment, function(value)
      (owner or draft):edit(note.id, value)
      if updated then updated() end
    end)
  end
  local function edit_at_cursor()
    local cursor = vim.api.nvim_win_get_cursor(win)
    local match
    for _, note in ipairs(draft.notes) do
      if at_jump(cursor) and note.id == jumped.id then edit_note(note); return end
      local r = note.range
      if r and not match and not before(cursor[1], cursor[2], r[1], r[2])
        and before(cursor[1], cursor[2], r[3], r[4]) then match = note end
    end
    if match then edit_note(match) else notify("No annotation here; move to one first") end
  end
  local function remove_on_line()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    for index = #draft.notes, 1, -1 do
      local note = draft.notes[index]
      local range = note.range
      if range then
        local last = range[3] - (range[4] == 0 and 1 or 0)
        if row >= range[1] and row <= last then
          if confirm_removal(note) then
            draft:remove(note.id)
            refresh()
          end
          return
        end
      end
    end
    notify("No annotation on this line")
  end
  local headings = markdown.headings(lines)
  local function jump_heading(direction, visual)
    if #headings == 0 then
      if not visual then notify("No Markdown headings") end
      return
    end
    local count = math.max(1, vim.v.count1)
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local target_row
    if direction > 0 then
      local found = 0
      for _, hrow in ipairs(headings) do
        if hrow > row then
          found = found + 1
          target_row = hrow
          if found == count then break end
        end
      end
      if not target_row then
        target_row = visual and #lines or headings[1]
      end
    else
      local found = 0
      for index = #headings, 1, -1 do
        local hrow = headings[index]
        if hrow < row then
          found = found + 1
          target_row = hrow
          if found == count then break end
        end
      end
      if not target_row then
        target_row = visual and 1 or headings[#headings]
      end
    end
    vim.api.nvim_win_set_cursor(win, { target_row, 0 })
  end
  for action, direction in pairs({ next_heading = 1, previous_heading = -1 }) do
    keys.map(source, "n", "reply", action, guarded(function() jump_heading(direction, false) end))
    keys.map(source, "x", "reply", action, guarded(function() jump_heading(direction, true) end))
  end
  local next_note = guarded(function() jump(1) end)
  local prev_note = guarded(function() jump(-1) end)
  keys.map(source, "n", "reply", "next_note", next_note)
  keys.map(source, "n", "reply", "previous_note", prev_note)
  -- Preserve native search, including direction, count, and wrapscan.
  keys.map(source, "n", "reply", "search_next", "n")
  keys.map(source, "n", "reply", "search_previous", "N")
  keys.map(source, "n", "reply", "edit", guarded(edit_at_cursor))
  keys.map(source, "n", "reply", "remove", guarded(remove_on_line))
  local function copy_selection()
    local mode = vim.fn.mode()
    assert(mode == "v" or mode == "V" or mode == "\22", "Use v or V to select text first")
    assert(services.copy, "Clipboard copy is unavailable on this client")
    local selected = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = mode, exclusive = false })
    local value = table.concat(selected, "\n")
    vim.cmd.normal({ args = { vim.api.nvim_replace_termcodes("<Esc>", true, false, true) }, bang = true })
    services.copy(value)
    notify("Copied selection")
  end
  keys.map(source, "x", "reply", "comment", guarded(comment_selection))
  keys.map(source, "x", "reply", "copy", guarded(copy_selection))
  keys.map(source, "n", "reply", "comment", guarded(comment_current_line))
  keys.map(source, "n", "reply", "general", guarded(function()
    comment(nil, "", function(value) draft:add_general(value) end)
  end))
  keys.map(source, "n", "reply", "yes", guarded(function() comment_current_line("Yes") end))
  keys.map(source, "n", "reply", "no", guarded(function() comment_current_line("No") end))
  function session:manage(return_to_picker)
    if (reply_drafts and reply_drafts.count() or #draft.notes) == 0 then notify("No annotations yet"); return end
    local view = vim.fn.winsaveview()
    local wrap, number = vim.wo[win].wrap, vim.wo[win].number
    local entries
    local function rows()
      local result = {}
      entries = reply_drafts and reply_drafts.entries() or {}
      if not reply_drafts then
        for _, note in ipairs(draft.notes) do entries[#entries + 1] = { note = note, owner = draft } end
      end
      for _, entry in ipairs(entries) do
        local note = entry.note
        local prefix = entry.reply and ("Reply " .. entry.reply .. " · ") or ""
        local location = note.range and string.format("L%d:%d", note.range[1], note.range[2] + 1) or "General"
        result[#result + 1] = prefix .. string.format("[%d] %s  %s", note.id, location,
          note.comment:gsub("%s+", " "))
      end
      return #result > 0 and result or { "No annotations left. " .. keys.press("notes", "back") .. " to go back." }
    end
    local buf = scratch(rows())
    manager = buf
    vim.api.nvim_win_set_buf(win, buf)
    vim.wo[win].number, vim.wo[win].wrap = false, false
    refresh()
    local function update()
      local row = vim.api.nvim_win_get_cursor(win)[1]
      vim.bo[buf].modifiable = true
      local lines = rows()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modifiable = false
      vim.api.nvim_win_set_cursor(win, { math.min(row, #lines), 0 })
    end
    local function back()
      if return_to_picker then
        session:close(false, true)
      else
        manager = nil
        vim.api.nvim_win_set_buf(win, source)
        vim.api.nvim_buf_delete(buf, { force = true })
        vim.wo[win].number, vim.wo[win].wrap = number, wrap
        refresh()
        vim.fn.winrestview(view)
      end
    end
    keys.map(buf, "n", "notes", "edit", guarded(function()
      local entry = entries[vim.api.nvim_win_get_cursor(win)[1]]
      if entry then edit_note(entry.note, update, entry.owner) end
    end))
    keys.map(buf, "n", "notes", "remove", guarded(function()
      local entry = entries[vim.api.nvim_win_get_cursor(win)[1]]
      if entry and confirm_removal(entry.note) then
        entry.owner:remove(entry.note.id)
        update()
        refresh()
      end
    end))
    keys.map(buf, "n", "notes", "back", guarded(back))
  end
  keys.map(source, "n", "reply", "manage", guarded(function() session:manage() end))
  local function preview_payload()
    preview = preview_buffer(win, session:payload(), function()
      vim.api.nvim_win_set_buf(win, source)
      preview = nil
    end, attempt_delivery)
  end
  keys.map(source, "n", "reply", "wrap", guarded(function()
    vim.wo[win].wrap = not vim.wo[win].wrap
    refresh_status()
  end))
  keys.map(source, "n", "reply", "preview", guarded(preview_payload))
  for _, kind in ipairs({ "copy", "insert", "send" }) do
    keys.map(source, "n", "reply", kind, function() attempt_delivery(kind) end)
  end
  if on_back then
    keys.map(source, "n", "reply", "list", guarded(function() session:close(false, true) end))
  end
  keys.map(source, "n", "reply", "close", function() session:close() end)
  vim.api.nvim_create_autocmd("QuitPre", { group = group, callback = function()
    if dirty() or editor then
      if not discard("Discard unfinished annotations?") then error("Annotations kept open", 0) end
      if editor and vim.api.nvim_buf_is_valid(editor) then vim.bo[editor].modified = false end
    end
  end })
  refresh()
  return session
end

local relative_time = core.relative_time

-- ASCII time labels fit six cells. Note counts are drawn over the empty second column.
local function picker_hints()
  return keys.hints("replies", { "j/k move", { "open", "open" }, { "manage", "manage" }, { "preview", "preview" },
    { "send", "send" }, { { "scroll_down", "scroll_up" }, "scroll" }, "/ search", { "close", "close" } })
end

local function picker_winbar(agent_title, folder)
  return statusline_text(agent_title == "Pi" and "PI REPLIES" or agent_title .. " REPLIES")
    .. (type(folder) == "string" and folder ~= "" and " %<· " .. statusline_text(folder:gsub("[%c]", " ")) .. " · "
      or " %<· ") .. "newest first"
end

local function reply_title(agent_title, folder)
  return (agent_title == "Pi" and "PI REPLY" or agent_title .. " REPLY")
    .. (type(folder) == "string" and folder ~= "" and " · " .. folder:gsub("[%c]", " ") or "")
end

local reply_columns = { { width = 6, align = "right" }, { width = 5, align = "right" } }
local note_column = 6 + #" │ "
local function reply_row(reply, text)
  return table_view.row(reply_columns, { relative_time(reply.timestamp), "", text })
end

function M.pick_replies(replies, target, services, agent_title, conversation, state_home, picker_opts)
  picker_opts = picker_opts or {}
  theme.apply()
  agent_title = agent_title or "Pi"
  assert(type(agent_title) == "string" and agent_title:match("%S") and #agent_title <= 80,
    "Invalid assistant title")
  agent_title = agent_title:gsub("[%c]", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  assert(type(replies) == "table" and #replies > 0,
    "No visible assistant replies in the active " .. agent_title .. " session")
  local lines = { "", -- Row 1 holds the keyboard hints; see refresh_hints.
    table_view.row(reply_columns, { "Time", "Notes", "Reply" }) }
  local by_row = {}
  for index = #replies, 1, -1 do
    local reply = replies[index]
    assert(type(reply) == "table" and type(reply.text) == "string" and #reply.text > 0
      and #reply.text <= 4 * 1024 * 1024, "Invalid " .. agent_title .. " reply")
    assert(not reply.text:find("[%z\1-\8\11-\31\127]"),
      agent_title .. " reply contains unsupported control characters")
    local excerpt = reply.text:match("([^\n]+)") or "(blank reply)"
    excerpt = excerpt:gsub("[%c]", " "):gsub("%s+", " ")
    lines[#lines + 1] = reply_row(reply, vim.fn.strcharpart(excerpt, 0, 200))
    by_row[#lines] = reply
  end
  local buf = scratch(lines)
  table_view.decorate(buf, reply_columns, 2, #lines, 2)
  local last_opened_ns = vim.api.nvim_create_namespace("rex-annotate-picker-last-opened")
  local last_opened_row
  local function apply_last_opened(row)
    vim.api.nvim_buf_clear_namespace(buf, last_opened_ns, 0, -1)
    vim.api.nvim_buf_set_extmark(buf, last_opened_ns, row - 1, 0, {
      virt_lines = { { { "── Last opened ──", "Comment" } } },
      virt_lines_above = true,
    })
  end
  -- Take one snapshot per pane. The divider is visual only, not a reply row.
  if conversation then
    local previous = seen.open(agent_title, conversation, seen.reply_key(replies[#replies]), state_home)
    if previous then
      for row = 3, #lines do
        if seen.reply_key(by_row[row]) == previous then
          last_opened_row = row
          apply_last_opened(row)
          break
        end
      end
    end
  end
  -- The adapter reports how many replies are older than your newest typed
  -- message. Rows run newest first from row 3, so reply i sits at row 3 + #replies - i.
  local last_message_ns = vim.api.nvim_create_namespace("rex-annotate-picker-last-message")
  local last_message_mark
  local last_message = picker_opts.last_message
  if type(last_message) == "table" and type(last_message.afterReplies) == "number"
      and last_message.afterReplies >= 0 and last_message.afterReplies % 1 == 0 then
    local after = math.min(last_message.afterReplies, #replies)
    local age = relative_time(last_message.timestamp)
    last_message_mark = after == 0 and { row = #lines, above = false } or { row = 3 + #replies - after, above = true }
    last_message_mark.label = "── Your last message" .. (age ~= "?" and (" · " .. age) or "") .. " ──"
  end
  local function apply_last_message()
    if not last_message_mark then return end
    vim.api.nvim_buf_clear_namespace(buf, last_message_ns, 0, -1)
    vim.api.nvim_buf_set_extmark(buf, last_message_ns, last_message_mark.row - 1, 0, {
      virt_lines = { { { last_message_mark.label, "Comment" } } },
      virt_lines_above = last_message_mark.above,
    })
  end
  apply_last_message()
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  table_view.window(win)
  local hint_height = 1
  local function refresh_hints()
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then return end
    hint_height = table_view.set_hints(buf, win, picker_hints())
  end
  refresh_hints()
  vim.wo[win].winbar = picker_winbar(agent_title, picker_opts.folder)
  local drafts = core.reply_drafts(target.block_id, #replies, target.heading, target.strip_file_urls)
  local note_marks = vim.api.nvim_create_namespace("rex-annotate-picker-notes")
  local function note_count(count) return count .. (count == 1 and " note" or " notes") end
  local function picker_status()
    local count = drafts.count()
    local send = count > 0 and keys.hints("replies", { { "send", "send" } })[1]
    vim.wo[win].statusline = " Rex Annotate · " .. statusline_text(agent_title)
      .. " active branch · " .. note_count(count) .. (send and " · " .. statusline_text(send) or "") .. " · %l/%L "
  end
  local function refresh_note_mark(row)
    local index = row - 2
    local count = drafts.count(index)
    if count == 0 then
      vim.api.nvim_buf_del_extmark(buf, note_marks, index)
    else
      vim.api.nvim_buf_set_extmark(buf, note_marks, row - 1, note_column, {
        id = index, virt_text = { { string.format("%5d", count), "Special" } },
        virt_text_pos = "overlay",
      })
    end
  end
  picker_status()
  local pending_marks = vim.api.nvim_create_namespace("rex-annotate-picker-summary-pending")
  local function clear_pending_mark(row)
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_del_extmark, buf, pending_marks, row)
    end
  end
  local function set_pending_mark(row)
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_set_extmark, buf, pending_marks, row - 1, 0, {
        id = row,
        virt_text = { { "  …", "Comment" } },
        virt_text_pos = "eol",
      })
    end
  end
  local function update_picker_row(row, summary_text)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local reply = by_row[row]
    if not reply then return end
    clear_pending_mark(row)
    local updated = reply_row(reply, summary_text)
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { updated })
    vim.bo[buf].modifiable = false
    table_view.decorate(buf, reply_columns, row, row)
    refresh_note_mark(row)
    if last_opened_row == row then apply_last_opened(row) end
    if last_message_mark and last_message_mark.row == row then apply_last_message() end
  end
  local summary_job
  if target and target.summary then
    local summary_items = {}
    for row = 3, #lines do
      local reply = by_row[row]
      if reply then
        local rkey = seen.reply_key(reply)
        local skey = rkey and vim.fn.sha256(vim.json.encode({ agent_title or "", conversation or "", rkey })) or nil
        summary_items[#summary_items + 1] = { row = row, key = skey, reply = reply }
      end
    end
    summary_job = summarizer_mod.start(summary_items, target.summary, {
      on_summary = function(row, text) update_picker_row(row, text) end,
      on_done = function(row) clear_pending_mark(row) end,
    })
    for row, text in pairs(summary_job.cached) do
      update_picker_row(row, text)
    end
    for row in pairs(summary_job.pending) do
      set_pending_mark(row)
    end
  end
  local function cancel_summaries()
    if summary_job then
      summary_job.cancel()
      summary_job = nil
    end
  end
  -- Drawing Markdown is the slow part of moving between replies. Draw each reply once while
  -- you read, and only switch buffers on a key. A row that is not ready is drawn on the spot.
  local render_markdown = target and target.render_markdown
  local previews = {} -- By row: { buf, options }. Kept, because a preview is never changed.
  local details = {} -- By row: { buf, options }. Used once, so no state survives a visit.
  local drawn_size
  local function discard(entry)
    if not entry then return end
    -- Later: a window that still shows the buffer would close with it.
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(entry.buf) then pcall(vim.api.nvim_buf_delete, entry.buf, { force = true }) end
    end)
  end
  local source_title = reply_title(agent_title, picker_opts.folder)
  local preview_win, preview_buf, preview_row, shown_preview
  local leave_preview
  local function close_reply_preview()
    if preview_win and vim.api.nvim_win_is_valid(preview_win) then leave_preview() end
    if preview_win and vim.api.nvim_win_is_valid(preview_win) then
      pcall(vim.api.nvim_win_close, preview_win, true)
    end
    if preview_buf then discard({ buf = preview_buf }) end
    preview_win, preview_buf, preview_row = nil, nil, nil
  end
  local function preview_height()
    -- Fit a short list: its rows, the title bar, and the dividers. Wrapped hints get extra room.
    local rows = #lines + 1 + (last_opened_row and 1 or 0) + (last_message_mark and 1 or 0)
    local list_height = math.max(5, math.min(rows, math.floor(vim.o.lines * 0.35))) + hint_height - 1
    -- Two status lines and the command line use the other three.
    return math.max(5, vim.o.lines - list_height - 3)
  end
  -- Tables are laid out for one window size, so a resize makes every drawing old.
  local function check_drawn_size()
    local size = table.concat({ vim.api.nvim_win_get_width(win), vim.o.lines, preview_height() }, "x")
    if size == drawn_size then return end
    drawn_size = size
    for row, entry in pairs(previews) do
      if row ~= preview_row then discard(entry) end
    end
    for _, entry in pairs(details) do discard(entry) end
    previews, details = {}, {}
  end
  function leave_preview()
    local entry = previews[preview_row]
    if shown_preview and shown_preview ~= entry then discard(shown_preview) end -- Replaced after a resize.
    if entry and entry == shown_preview and not entry.options then
      -- Drawn on the spot. Keep it only if the plugin had time to finish.
      entry.options = markdown.drawn_options(preview_win, render_markdown)
      if not entry.options then
        previews[preview_row] = nil
        discard(entry)
      end
    end
    shown_preview = nil
  end
  local function update_reply_preview()
    if not (preview_win and vim.api.nvim_win_is_valid(preview_win)
        and preview_buf and vim.api.nvim_buf_is_valid(preview_buf)
        and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf) then
      return
    end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local reply = by_row[row]
    if not reply then
      if preview_row ~= 0 then
        leave_preview()
        preview_row = 0
        vim.api.nvim_win_set_buf(preview_win, preview_buf)
        preview_window(preview_win)
        vim.wo[preview_win].winbar = " Reply preview"
      end
      return
    end
    if preview_row == row then return end
    if preview_row then leave_preview() end
    preview_row = nil
    check_drawn_size()
    preview_row = row
    local entry = previews[row]
    if entry and vim.api.nvim_buf_is_valid(entry.buf) then
      show_drawn(preview_win, entry.buf, entry.options)
      vim.api.nvim_win_call(preview_win, function()
        vim.fn.winrestview({ lnum = 1, col = 0, coladd = 0, curswant = 0, topline = 1, leftcol = 0, skipcol = 0 })
      end)
    else
      local reply_lines = vim.split(reply.text, "\n", { plain = true })
      entry = { buf = scratch(reply_lines) }
      previews[row] = entry
      vim.api.nvim_win_set_buf(preview_win, entry.buf)
      local used_rich = false
      if render_markdown then
        used_rich = markdown.apply_rich(entry.buf, reply_lines, render_markdown)
      else
        markdown.apply(entry.buf, reply_lines)
      end
      if not used_rich then
        vim.wo[preview_win].conceallevel = 0
        entry.options = {}
      end
    end
    shown_preview = entry
    vim.wo[preview_win].statusline = " "
    vim.wo[preview_win].winbar = " Reply preview (" .. statusline_text(relative_time(reply.timestamp)) .. ") %<"
      .. statusline_text(table.concat(keys.hints("replies", { { "open", "annotate" } })):gsub("^.", "· %0"))
  end
  local function open_reply_preview()
    if vim.o.lines < 12 or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
      return
    end
    if preview_win and vim.api.nvim_win_is_valid(preview_win) then
      update_reply_preview()
      return
    end
    vim.api.nvim_set_current_win(win)
    vim.cmd("belowright " .. preview_height() .. "new")
    preview_win = vim.api.nvim_get_current_win()
    preview_buf = scratch({ "(Move to a reply row to preview)" })
    vim.api.nvim_win_set_buf(preview_win, preview_buf)
    preview_window(preview_win)
    preview_row = nil
    vim.api.nvim_set_current_win(win)
    -- Changing buffers and heights can scroll the hints and column names away.
    -- Neovim still scrolls down when the selected row needs it.
    vim.fn.winrestview({ topline = 1 })
    update_reply_preview()
  end
  local draw_later
  local picker_group = vim.api.nvim_create_augroup("rex-annotate-picker-" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("CursorMoved", { group = picker_group, buffer = buf, callback = function()
    update_reply_preview()
    draw_later(DRAW_AHEAD_IDLE_MS)
  end })
  -- Draw ahead, nearest rows first, one short step at a time and only while no key arrives.
  local last_key = 0
  local key_listener = vim.api.nvim_create_namespace("rex-annotate-picker-keys-" .. buf)
  vim.on_key(function() last_key = vim.uv.now() end, key_listener)
  local drawing = false
  local function next_drawing()
    local current = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
      and vim.api.nvim_win_get_cursor(win)[1] or preview_row or 3
    local with_previews = vim.o.lines >= 12
    for distance = 0, #lines do
      for _, row in ipairs({ current + distance, current - distance }) do
        local reply = by_row[row]
        if reply and #reply.text <= DRAW_AHEAD_BYTES then
          if with_previews and previews[row] == nil then return previews, row end
          if distance <= DRAW_AHEAD_DETAILS and details[row] == nil then return details, row end
        end
      end
    end
  end
  local draw_ahead
  function draw_later(delay)
    if drawing then return end
    drawing = true
    defer(draw_ahead, delay)
  end
  function draw_ahead()
    drawing = false
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then return end
    check_drawn_size()
    local entries, row = next_drawing()
    if not entries then return end
    local mode = vim.api.nvim_get_mode()
    if mode.blocking or mode.mode ~= "n" or vim.uv.now() - last_key < DRAW_AHEAD_IDLE_MS then
      return draw_later(DRAW_AHEAD_IDLE_MS)
    end
    drawing = true
    window_options() -- Look the names up now, not on a key.
    local detail, size = entries == details, drawn_size
    local reply_lines = vim.split(by_row[row].text, "\n", { plain = true })
    local entry = { buf = scratch(reply_lines) }
    local width, height = vim.api.nvim_win_get_width(win), preview_height()
    if detail then
      -- The plugin draws what fits: two status lines, the command line, and the help bar take the rest.
      height = vim.o.lines - 3
      height = math.max(1, height - math.min(#reply_help(source_title, width, true), math.max(1, height - 3)))
    end
    markdown.prepare(entry.buf, reply_lines, render_markdown, { width = width, height = height, from_list = not detail },
      detail and reply_window or preview_window, function(options)
        drawing = false
        entry.options = options
        if size ~= drawn_size or not vim.api.nvim_buf_is_valid(buf) or entries[row] then
          discard(entry)
        elseif options then
          entries[row] = entry
          if detail and render_markdown then markdown.parse_ahead(entry.buf) end
        else
          discard(entry)
          entries[row] = false -- It cannot be drawn ahead; do not try again.
        end
        draw_later(1)
      end)
  end
  vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, { group = picker_group, callback = function()
    refresh_hints()
    draw_later(DRAW_AHEAD_IDLE_MS)
  end })
  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, { group = picker_group, buffer = buf, callback = function()
    cancel_summaries()
    vim.on_key(nil, key_listener)
    for _, entries in ipairs({ previews, details }) do
      for _, entry in pairs(entries) do discard(entry) end
    end
  end })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = picker_group, once = true, callback = cancel_summaries })
  local function can_quit()
    return not drafts.dirty() or keys.discard("Discard unfinished annotations?")
  end
  local function guard_quit(buffer)
    vim.api.nvim_create_autocmd("QuitPre", { buffer = buffer, callback = function()
      if not can_quit() then error("Annotations kept open", 0) end
    end })
  end
  guard_quit(buf)
  local function quit()
    if not can_quit() then return end
    cancel_summaries()
    close_reply_preview()
    drafts.mark_clean() -- Do not prompt again during the native quit event.
    if services.quit then services.quit() else vim.cmd("qa!") end
  end
  vim.api.nvim_win_set_cursor(win, { 3, 0 })
  if picker_opts.show_preview ~= false then
    open_reply_preview()
  end
  draw_later(DRAW_AHEAD_IDLE_MS)
  local picker = { picker = buf, replies = replies }
  local function open_reply(row)
    local reply = by_row[row]
    assert(reply, "Select an assistant reply first")
    close_reply_preview()
    check_drawn_size()
    local drawn = details[row] or nil
    details[row] = nil
    if drawn and not vim.api.nvim_buf_is_valid(drawn.buf) then drawn = nil end
    draw_later(DRAW_AHEAD_IDLE_MS)
    local selected_cursor = vim.api.nvim_win_get_cursor(win)
    local picker_options = {
      wrap = vim.wo[win].wrap,
      number = vim.wo[win].number,
      cursorline = vim.wo[win].cursorline,
      conceallevel = vim.wo[win].conceallevel,
      concealcursor = vim.wo[win].concealcursor,
      winbar = vim.wo[win].winbar,
    }
    local function on_back()
      if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(buf) then return false end
      vim.api.nvim_win_set_buf(win, buf)
      refresh_hints() -- The pane may have a new width.
      vim.wo[win].wrap = picker_options.wrap
      vim.wo[win].number = picker_options.number
      vim.wo[win].cursorline = picker_options.cursorline
      vim.wo[win].conceallevel = picker_options.conceallevel
      vim.wo[win].concealcursor = picker_options.concealcursor
      vim.wo[win].winbar = picker_options.winbar
      for index = 3, #lines do refresh_note_mark(index) end
      picker_status()
      vim.api.nvim_win_set_cursor(win, selected_cursor)
      vim.api.nvim_set_current_win(win)
      open_reply_preview()
      return true
    end
    picker.editor = M.open(reply.text, target, services, source_title, on_back, drafts, row - 2, drawn)
    return picker.editor
  end
  keys.map(buf, "n", "replies", "open", guarded(function()
    return open_reply(vim.api.nvim_win_get_cursor(win)[1])
  end))
  keys.map(buf, "n", "replies", "manage", guarded(function()
    if drafts.count() == 0 then notify("No annotations yet"); return end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    open_reply(by_row[row] and row or 3):manage(true)
  end))
  local function deliver_draft(kind, payload)
    if not deliver_payload(services, kind, payload) then return end
    drafts.mark_clean()
    if kind == "copy" then notify("Copied annotations") else quit() end
  end
  keys.map(buf, "n", "replies", "send", guarded(function()
    if drafts.count() == 0 then notify("No annotations yet"); return end
    deliver_draft("send", drafts.format())
  end))
  keys.map(buf, "n", "replies", "preview", guarded(function()
    local payload = drafts.format()
    assert(payload ~= "", "Add an annotation first")
    close_reply_preview()
    local saved_view = vim.fn.winsaveview()
    local winbar, wrap = vim.wo[win].winbar, vim.wo[win].wrap
    local preview = preview_buffer(win, payload, function()
      vim.api.nvim_win_set_buf(win, buf)
      refresh_hints()
      vim.wo[win].winbar, vim.wo[win].wrap = winbar, wrap
      vim.fn.winrestview(saved_view)
      open_reply_preview()
    end, guarded(function(kind)
      deliver_draft(kind, payload)
    end))
    vim.wo[win].winbar = " Feedback preview %<· " .. statusline_text(table.concat(keys.hints("preview",
      { { "send", "send" }, { "insert", "insert" }, { "copy", "copy" }, { "back", "back" } }), " · "))
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    vim.wo[win].breakindent = true
    vim.wo[win].breakindentopt = "list:-1"
    guard_quit(preview)
  end))
  local function scroll_reply_preview(direction)
    if not (preview_win and vim.api.nvim_win_is_valid(preview_win)) then return end
    vim.api.nvim_win_call(preview_win, function()
      local height = math.max(1, math.floor(vim.api.nvim_win_get_height(preview_win) / 2))
      local key = direction > 0 and "<C-e>" or "<C-y>"
      vim.cmd.normal({ bang = true, args = { height .. vim.keycode(key) } })
    end)
  end
  keys.map(buf, "n", "replies", "scroll_down", guarded(function() scroll_reply_preview(1) end))
  keys.map(buf, "n", "replies", "scroll_up", guarded(function() scroll_reply_preview(-1) end))
  keys.map(buf, "n", "replies", "close", quit)
  picker.select = open_reply
  return picker
end

local api
function api(method, args)
  if method == "com.superlogical.terminal.process" and core.step_is_ready(args.session_id) then
    return (core.run_step(api, "process", args))
  end
  local result = vim.system({ "rex", "--timeout", "5s", "api", "call", method, "-" }, {
    stdin = vim.json.encode(args), text = true, timeout = 6000,
  }):wait()
  assert(result.code == 0, "Rex request failed or timed out; draft kept. " .. (result.stderr or ""))
  return vim.json.decode(result.stdout)
end

-- The pane's folder, shown so a wrong target is easy to spot.
local function pane_folder(original)
  local cwd = original and original.cwd
  if type(cwd) ~= "string" or cwd == "" then return nil end
  return vim.fn.fnamemodify(cwd, ":~")
end

local function detect_agent(target)
  return core.identity(api("com.superlogical.terminal.process", {
    session_id = target.session_id, block_id = target.block_id, args = vim.empty_dict(),
  }))
end

-- Run a delivery step in one Rex process; see core.steps.
local function deliver_step(target)
  return function(step, _, ...) return core.run_step(api, step, target, ...) end
end

-- Pi gets its message through its bridge, so no delivery step has given focus back and hidden this view.
local function leave(target)
  if not vim.env.REX_BLOCK then return end
  local ok, _, focused, hidden = pcall(core.run_step, api, "leave", target, vim.env.REX_BLOCK)
  if ok then target.focus_restored, target.hidden = focused, hidden end
end

-- A sent message hides the view first, and closes it once Rex has finished hiding it. Sleeping
-- keeps Neovim from drawing the list behind a closed reply in the meantime.
local HIDDEN_MS = 500
local function quit_view(target)
  if target.hidden then vim.uv.sleep(HIDDEN_MS) end
  vim.cmd("qa!")
end

-- The agent the open action saw in the pane, or nil.
local function launched_agent(target)
  return type(target.process) == "table" and core.identity(target.process) or nil
end

-- Ask the agent seen at launch without waiting. nil if there is none; the caller then asks as usual.
local function ask_early(target, agent, op)
  if not agent or agent.agent == "Pi" then return nil end
  local ok, answer = pcall(core.start_agent_request, target, agent, { op = op })
  return ok and answer or nil
end

-- The messages you typed in the target pane's conversation, for bookmarks tab 2.
function M.load_messages(target)
  -- Most likely the pane still runs the agent it had, so ask it now and check that meanwhile.
  local guess = launched_agent(target)
  local started = ask_early(target, guess, "messages")
  local original = detect_agent(target)
  if not original then error("No coding agent is running in this pane", 0) end
  local response
  if original.agent == "Pi" then
    local ok, result = pcall(core.pi_request, target, original.pid, { op = "messages" })
    if not ok and tostring(result):find("Unsupported Pi annotation request", 1, true) then
      error("This Pi needs the updated rex-annotation bridge. Reload Pi when it is safe to clear session-only auth.", 0)
    end
    assert(ok, result)
    response = result
  else
    response = started and core.same_process(guess, original) and started()
      or core.agent_request(target, original, { op = "messages" })
  end
  assert(type(response.messages) == "table", "Agent adapter returned no message list")
  return { agent = original.agent, folder = pane_folder(original), messages = response.messages,
    truncated = response.truncated == true }
end

local function pi_sender(target, pid, session_id)
  return function(value)
    local ok, result = pcall(core.pi_request, target, pid, { op = "send", sessionId = session_id, text = value })
    if not ok and tostring(result):find("Unsupported Pi annotation request", 1, true) then
      error("Pi Send needs the updated rex-annotation bridge; nothing was sent. Reload Pi only when it is safe to clear session-only auth.", 0)
    end
    assert(ok, result)
    return result
  end
end

-- Paste a bookmark into the target pane's agent and submit it. The panel opens without
-- reading the agent, so find its process and conversation now; core.send checks both again.
function M.send_bookmark(target, payload)
  local guess = launched_agent(target) -- As in M.load_messages.
  local started = ask_early(target, guess, "replies")
  local early_status
  if guess and guess.agent == "Pi" then
    local ok, status = pcall(core.pi_request, target, guess.pid, { op = "status" })
    early_status = ok and status or nil
  end
  local original = detect_agent(target)
  if early_status and core.same_process(guess, original) then
    -- This was the check right before the send, so core.send need not repeat it.
    pi_sender(target, original.pid, early_status.sessionId)(payload)
    leave(target)
    return
  end
  if not original then error("No coding agent is running in this pane; nothing was sent", 0) end
  if original.agent == "Pi" then
    local session_id = core.pi_request(target, original.pid, { op = "status" }).sessionId
    core.send(api, target, original, payload, pi_sender(target, original.pid, session_id))
    leave(target)
    return
  end
  -- "replies" also names a new conversation that has no transcript yet; "validate" does not.
  local function conversation() return core.agent_request(target, original, { op = "replies" }).sessionId end
  local ok, session_id = pcall(function()
    if started and core.same_process(guess, original) then return started().sessionId end
    return conversation()
  end)
  -- Like Annotate, still deliver to an Antigravity pane whose conversation cannot be read.
  if not ok and original.agent ~= "Antigravity" then error(session_id, 0) end
  target.focus_restored, target.hidden = core.send(api, target, original, payload, nil, ok and function()
    assert(conversation() == session_id, "Agent conversation changed")
  end or nil, deliver_step(target), vim.env.REX_BLOCK)
end

-- Opt-in launch record for diagnosing which pane an action targeted. IDs and labels only.
local function write_debug(target)
  local uv = vim.uv
  local home = vim.env.XDG_STATE_HOME
  if not home or home == "" then home = vim.fn.expand("~/.local/state") end
  local directory = home .. "/rex-annotation"
  vim.fn.mkdir(directory, "p", 448) -- 0700
  local path = directory .. "/debug.log"
  local stat = uv.fs_stat(path)
  if stat and stat.size >= 1024 * 1024 then uv.fs_rename(path, path .. ".1") end -- Keep at most ~2 MiB.
  local fd = uv.fs_open(path, "a", 384) -- 0600
  if not fd then return end
  uv.fs_fchmod(fd, 384)
  uv.fs_write(fd, vim.json.encode({ time = os.date("!%Y-%m-%dT%H:%M:%SZ"), mode = target.mode or "annotate",
    launch = target.debug }) .. "\n")
  uv.fs_close(fd)
end

-- The iPad app sometimes keeps its keyboard on the old pane: the open action's request to show
-- the tab can run before the palette has closed. Once this pane runs, ask the app again, unless
-- you have moved on to another tab or pane. Runs in the background; failures are ignored.
function M.refocus_ios(target, block)
  if not (target.ios and not target.separate_tab and not target.remote and target.client_id and block) then return end
  local function rex_call(method, args, on_result)
    pcall(vim.system, { "rex", "--timeout", "3s", "api", "call", method, "-" },
      { stdin = vim.json.encode(args), text = true, timeout = 4000 }, function(result)
        vim.schedule(function() on_result(result) end)
      end)
  end
  local function show_tab()
    rex_call("client.perform", { client_id = target.client_id, action = "session.select",
      args = { session_id = target.session_id, window_id = target.window_id }, timeout_ms = 3000 }, function() end)
  end
  -- take_backs: how many more times this check may take focus back from the source pane.
  local function check(take_backs)
    rex_call("session.view", { session_id = target.session_id }, function(result)
      if result.code ~= 0 then return end
      local ok, view = pcall(vim.json.decode, result.stdout)
      if not ok or type(view) ~= "table" or view.active_window_id ~= target.window_id then return end
      for _, window in ipairs(view.windows or {}) do
        if window.window_id == target.window_id then
          if window.focused_block_id == block then
            show_tab()
          elseif take_backs > 0 and window.focused_block_id == target.block_id then
            -- The app moved focus back to the source pane; give it to this pane again first.
            rex_call("session.focus_block", { session_id = target.session_id, block_id = block }, function(focused)
              if focused.code ~= 0 then return end
              show_tab()
              -- Recorded on an iPad: the app can move it back once more, 0.57-0.82 s after the
              -- view opened. Having moved it back once, a second move is the app's too.
              if take_backs > 1 then vim.defer_fn(function() check(take_backs - 1) end, 600) end
            end)
          end
        end
      end
    end)
  end
  vim.defer_fn(function() check(2) end, 300)
  -- A slow palette close can still take the keyboard after the first check, so ask once more.
  -- By then a move to the source pane may be yours, so this check never takes focus back.
  vim.defer_fn(function() check(0) end, 1200)
end

-- Show at once the header of the view that is opening, in its final place, while the replies are
-- read. detail: whether the newest reply opens, not the list. Returns how to take it away again;
-- the next view must follow without a redraw in between.
local function show_opening(original, detail)
  local win = vim.api.nvim_get_current_win()
  local folder = pane_folder(original)
  local before = {}
  for _, name in ipairs({ "winbar", "statusline", "wrap", "number", "cursorline", "list", "listchars" }) do
    before[name] = vim.wo[win][name]
  end
  -- Pi answers within a few milliseconds: a text would only flash.
  local text = original.agent == "Pi" and "" or "Reading the replies…"
  local buf = scratch({})
  vim.api.nvim_win_set_buf(win, buf)
  local header, header_win
  local function fill(lines)
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
  end
  if detail then
    set_annotation_colors()
    header, header_win = open_header(win)
    local width = vim.api.nvim_win_get_width(win)
    draw_header(header, header_win, win, reply_help(reply_title(original.agent, folder), width, true))
    fill(table_view.centered(text, width, vim.api.nvim_win_get_height(win)))
  else
    vim.wo[win].winbar = picker_winbar(original.agent, folder)
    fill(table_view.loading_lines(win, picker_hints(), table_view.row(reply_columns, { "Time", "Notes", "Reply" }), text))
    table_view.window(win)
    vim.wo[win].cursorline = false
    table_view.decorate(buf, reply_columns, 2, 2, 2)
    table_view.set_hints(buf, win, picker_hints())
  end
  vim.wo[win].statusline = " Rex Annotate · reading… "
  vim.cmd.redraw()
  return function()
    if header_win and vim.api.nvim_win_is_valid(header_win) then vim.api.nvim_win_close(header_win, true) end
    if header and vim.api.nvim_buf_is_valid(header) then vim.api.nvim_buf_delete(header, { force = true }) end
    if not vim.api.nvim_win_is_valid(win) then return end
    vim.api.nvim_win_set_buf(win, scratch({}))
    if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
    for name, value in pairs(before) do vim.wo[win][name] = value end
  end
end

function M.start(target)
  keys.use(target.keys)
  theme.use(target.theme)
  -- Ask for the replies first: everything below fits in the wait for them.
  local original, request
  if target.mode ~= "bookmarks" then
    original = launched_agent(target)
    request = ask_early(target, original, "replies")
  end
  theme.apply()
  if type(target.debug) == "table" then pcall(write_debug, target) end
  M.refocus_ios(target, vim.env.REX_BLOCK)
  -- Covers q, :quit/:qa, and the startup-error screen, but only after any
  -- discard confirmation has allowed exit. Never steal deliberately moved focus.
  vim.api.nvim_create_autocmd("VimLeavePre", { once = true, callback = function()
    if target.focus_restored or not vim.env.REX_BLOCK or not target.window_id then return end
    local ok, err = pcall(core.run_step, api, "focus", target, vim.env.REX_BLOCK)
    if not ok then notify("Could not restore source focus: " .. tostring(err)) end
  end })
  local close_opening = function() end
  local ok, err = pcall(function()
    if target.mode == "bookmarks" then
      dofile(directory .. "bookmarks_view.lua").start(target, {
        messages = function() return M.load_messages(target) end,
        folder = pane_folder(launched_agent(target)),
        send = function(payload) return M.send_bookmark(target, payload) end,
        quit = function() quit_view(target) end,
      })
      return
    end
    if type(target.process) ~= "table" then original = detect_agent(target) end
    if original then
      close_opening = show_opening(original, target.auto_open_latest ~= false)
      -- Runs while the request for the replies waits for its answer.
      vim.schedule(function() pcall(markdown.warm_up, target.render_markdown == nil or target.render_markdown) end)
    end
    local pi_response, native_response
    local snapshot
    if original and original.agent == "Pi" then
      local ok, result = pcall(core.pi_request, target, original.pid, { op = "replies" })
      if not ok and tostring(result):find("Unsupported Pi annotation request", 1, true) then
        error("Pi PID " .. original.pid .. " needs the updated rex-annotation bridge. Install this checkout in Pi; "
          .. "reload that process only when it is safe to clear session-only auth.")
      end
      assert(ok, result)
      pi_response = result
      assert(type(pi_response.replies) == "table", "Pi bridge returned no reply list")
    elseif original then
      local agent_ok, result = pcall(request or core.agent_request, target, original, { op = "replies" })
      if agent_ok and type(result) == "table" and type(result.replies) == "table" and #result.replies > 0 then
        native_response = result
      elseif original.agent == "Antigravity" then
        -- Fall back to terminal snapshot while keeping `original` so insert/send still work.
        snapshot = core.capture(api, target)
      else
        assert(agent_ok, result)
        native_response = result
        assert(type(native_response.replies) == "table", "Agent adapter returned no reply list")
      end
    else
      snapshot = core.capture(api, target)
    end
    local validate_session = native_response and function()
      core.agent_request(target, original, { op = "validate", sessionId = native_response.sessionId })
    end or nil
    local services = {
      -- Pi uses its exact-session editor API; raw terminal paste still needs a readiness check.
      insert_requires_confirmation = pi_response == nil,
      copy = function(payload)
        core.copy_clipboard(target, payload, {
          unavailable_message = "Clipboard copy is unavailable from Rex on iPhone or iPad",
          fail_message = "Clipboard failed; draft kept",
        })
      end,
      insert = function(payload)
        local pi_insert = pi_response and function(value)
          return core.pi_request(target, original.pid, { op = "insert", sessionId = pi_response.sessionId, text = value })
        end or nil
        target.focus_restored = core.insert(api, target, original, payload, pi_insert, validate_session,
          deliver_step(target), vim.env.REX_BLOCK)
      end,
      send = function(payload)
        local pi_send = pi_response and pi_sender(target, original.pid, pi_response.sessionId) or nil
        target.focus_restored, target.hidden = core.send(api, target, original, payload, pi_send, validate_session,
          deliver_step(target), vim.env.REX_BLOCK)
        if pi_send then leave(target) end
      end,
      quit = function() quit_view(target) end,
    }
    local response = pi_response or native_response
    close_opening()
    close_opening = function() end
    if response then
      if target.summary == nil then target.summary = true end
      if target.render_markdown == nil then target.render_markdown = true end
      local auto_open = target.auto_open_latest ~= false
      local picker = M.pick_replies(response.replies, target, services, original.agent, response.sessionId, nil,
        { show_preview = not auto_open, last_message = response.lastMessage, folder = pane_folder(original) })
      if auto_open then
        picker.select(3)
      end
    else
      M.open(snapshot, target, services)
    end
  end)
  if ok and target.init then -- After the view is drawn, so a slow file cannot delay it and an error stays visible.
    vim.cmd.redraw()
    vim.schedule(function()
      local ran, problem = pcall(dofile, target.init)
      if not ran then notify("init: " .. tostring(problem)) end
    end)
  end
  if ok and vim.env.REX_BLOCK then
    -- After the view is drawn, start what a delivery needs. Pi answers its own checks.
    vim.defer_fn(function()
      local agent = original or launched_agent(target)
      local steps = target.mode == "bookmarks" and 3 or 2
      core.get_ready(target.session_id, agent and agent.agent == "Pi" and 2 or steps,
        target.mode == "bookmarks" and not (agent and agent.agent == "Pi") or (agent ~= nil and agent.agent ~= "Pi"))
    end, 50)
  end
  if not ok then
    local heading = target.mode == "bookmarks" and "Rex Bookmarks" or "Rex Annotate"
    local error_lines = { heading .. " could not open:" }
    vim.list_extend(error_lines, vim.split(tostring(err), "\n", { plain = true }))
    vim.list_extend(error_lines, { "", keys.press("reply", "close") .. " to close. No input was sent." })
    local buf = scratch(error_lines)
    close_opening()
    vim.wo[0].winbar, vim.wo[0].statusline = "", ""
    vim.api.nvim_win_set_buf(0, buf)
    keys.map(buf, "n", "reply", "close", function() vim.cmd("qa!") end)
  end
end

return M
