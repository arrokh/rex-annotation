-- Visual formatting only. Keep source text, byte offsets and Vim motions intact.
local M = {}
local ns = vim.api.nvim_create_namespace("rex-annotate-markdown")

function M.apply(buf, lines)
  local function mark(row, start_col, end_col, group)
    if start_col < end_col then
      vim.api.nvim_buf_set_extmark(buf, ns, row, start_col, {
        end_col = end_col, hl_group = group, priority = 80,
      })
    end
  end
  local function conceal(row, first, last)
    if first < last then
      vim.api.nvim_buf_set_extmark(buf, ns, row, first, {
        end_col = last, priority = 81, hl_group = "Comment",
      })
    end
  end
  local function inline(row, text, hide)
    if #text > 8192 then return end -- Keep very long generated lines cheap to open.
    -- Recognize simple inline spans, not nested or reference-style links.
    local patterns = {
      { "`([^`]+)`", "RexMarkdownInlineCode", 1 },
      { "%*%*([^*]+)%*%*", "RexMarkdownBold", 2 },
      { "%[([^%[%]]+)%]%([^%s()]+%)", "RexMarkdownLink", 1 },
    }
    -- Process each style independently so a link inside bold keeps its label.
    local code_spans = {}
    for format_index, format in ipairs(patterns) do
      local from, code_index = 1, 1
      while from <= #text do
        local first, last, content = text:find(format[1], from)
        if not first then break end
        local in_code = false
        if format_index ~= 1 then
          while code_spans[code_index] and code_spans[code_index][2] < first do code_index = code_index + 1 end
          local code = code_spans[code_index]
          in_code = code and ((first >= code[1] and first <= code[2]) or (last >= code[1] and last <= code[2]))
        end
        if not in_code and (first == 1 or text:sub(first - 1, first - 1) ~= "\\") then
          if format_index == 1 then code_spans[#code_spans + 1] = { first, last } end
          local start = first - 1 + format[3]
          mark(row, start, start + #content, format[2])
          if hide then
            conceal(row, first - 1, start)
            conceal(row, start + #content, last)
          end
        end
        from = last + 1
      end
    end
  end
  local function cells(text)
    -- Ambiguous separators (escaped pipes or pipes in code) stay unaligned.
    if text:find("\\|", 1, true) or text:find("`[^`]*|[^`]*`") then return nil end
    local first = text:match("^ ? ? ?()|")
    if not first or not text:match("|[ \t]*$") then return nil end
    local result = {}
    for pos in text:gmatch("()|") do
      if #result == 12 then return nil end
      result[#result + 1] = pos
    end
    return #result >= 3 and result or nil
  end
  local function table_block(start)
    local header, separator = cells(lines[start]), lines[start + 1] and cells(lines[start + 1])
    if not header or not separator or #header ~= #separator then return nil end
    for col = 1, #separator - 1 do
      if not vim.trim(lines[start + 1]:sub(separator[col] + 1, separator[col + 1] - 1)):match("^:?-+:?$") then return nil end
    end
    local positions, widths = { [start] = header, [start + 1] = separator }, {}
    local finish = start + 1
    for index = start + 2, #lines do
      local positions_on_line = cells(lines[index])
      if not positions_on_line or #positions_on_line ~= #header then break end
      positions[index] = positions_on_line
      finish = index
    end
    local align = true
    for index = start, finish do
      local pipes = positions[index]
      for col = 1, #pipes - 1 do
        local width = vim.fn.strdisplaywidth(lines[index]:sub(pipes[col] + 1, pipes[col + 1] - 1))
        if width > 48 then align = false end
        widths[col] = math.max(widths[col] or 0, width)
      end
    end
    for index = start, finish do
      local pipes = positions[index]
      if index == start then mark(index - 1, 0, #lines[index], "RexMarkdownHeading") end
      for col, pos in ipairs(pipes) do
        mark(index - 1, pos - 1, pos, "RexMarkdownMarker")
        if align and col > 1 then
          local width = vim.fn.strdisplaywidth(lines[index]:sub(pipes[col - 1] + 1, pos - 1))
          local padding = widths[col - 1] - width
          if padding > 0 then
            vim.api.nvim_buf_set_extmark(buf, ns, index - 1, pos - 1, {
              virt_text = { { string.rep(index == start + 1 and "-" or " ", padding) } }, virt_text_pos = "inline",
            })
          end
        end
      end
    end
    return finish
  end
  local function block(row, group)
    vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { line_hl_group = group, priority = 75 })
  end
  vim.api.nvim_set_hl(0, "RexMarkdownHeading", { bold = true, default = true })
  vim.api.nvim_set_hl(0, "RexMarkdownBold", { bold = true, default = true })
  vim.api.nvim_set_hl(0, "RexMarkdownMarker", { link = "Special", default = true })
  vim.api.nvim_set_hl(0, "RexMarkdownQuote", { italic = true, default = true })
  vim.api.nvim_set_hl(0, "RexMarkdownCode", { link = "NormalFloat", default = true })
  vim.api.nvim_set_hl(0, "RexMarkdownInlineCode", { link = "String", default = true })
  vim.api.nvim_set_hl(0, "RexMarkdownLink", { underline = true, default = true })
  local fence, table_end
  for i, text in ipairs(lines) do
    local row = i - 1
    if not fence and (not table_end or i > table_end) and text:find("|", 1, true) then table_end = table_block(i) end
    if table_end and i <= table_end then
      inline(row, text, false)
    else
      local indent, run, rest = text:match("^( *)(`+)(.*)$")
      if not run then indent, run, rest = text:match("^( *)(~+)(.*)$") end
      local marker = run and #indent <= 3 and #run >= 3 and run:sub(1, 1)
      if fence then
        block(row, "RexMarkdownCode")
        if marker == fence.char and #run >= fence.length and not rest:find("%S") then
          mark(row, #indent, #text, "RexMarkdownMarker")
          fence = nil
        end
      elseif marker and (marker ~= "`" or not rest:find("`", 1, true)) then
        fence = { char = marker, length = #run }
        block(row, "RexMarkdownCode")
        mark(row, #indent, #text, "RexMarkdownMarker")
      else
        local padding, heading, content = text:match("^( *)(#+)[ \t]+()")
        if not heading then padding, heading = text:match("^( *)(#+)$") end
        if heading and #padding <= 3 and #heading <= 6 then
          mark(row, #padding, #padding + #heading, "RexMarkdownMarker")
          if content then mark(row, content - 1, #text, "RexMarkdownHeading") end
        else
          local spaces, quote = text:match("^( *)(>)")
          if quote and #spaces <= 3 then
            mark(row, #spaces, #spaces + 1, "RexMarkdownMarker")
            mark(row, #spaces + 1, #text, "RexMarkdownQuote")
          else
            local prefix, bullet = text:match("^([ \t]*)([-+*])[ \t]+")
            if not bullet then prefix, bullet = text:match("^([ \t]*)(%d+[.)])[ \t]+") end
            if bullet then mark(row, #prefix, #prefix + #bullet, "RexMarkdownMarker") end
          end
        end
        inline(row, text, true)
      end
    end
  end
end

local rich_state = { checked = false, plugin = nil }
local inline_highlights_set = false

local function load_render_markdown(opts)
  if opts == false or (type(opts) == "table" and opts.enabled == false) then
    return nil
  end
  if rich_state.checked then
    return rich_state.plugin
  end
  rich_state.checked = true
  local data = vim.fn.stdpath("data")
  local candidates = {}
  if type(opts) == "table" and type(opts.path) == "string" and opts.path ~= "" then
    candidates[#candidates + 1] = opts.path
  end
  candidates[#candidates + 1] = data .. "/lazy/render-markdown.nvim"
  candidates[#candidates + 1] = data .. "/site/pack/packer/start/render-markdown.nvim"
  candidates[#candidates + 1] = data .. "/site/pack/deps/start/render-markdown.nvim"

  local found_path
  for _, candidate in ipairs(candidates) do
    if vim.fn.isdirectory(candidate) == 1 then
      found_path = candidate
      break
    end
  end
  if not found_path then
    return nil
  end

  local site_path = data .. "/site"
  if vim.fn.isdirectory(site_path) == 1 then
    vim.opt.rtp:prepend(site_path)
  end
  local ts_runtime = data .. "/lazy/nvim-treesitter/runtime"
  if vim.fn.isdirectory(ts_runtime) == 1 then
    vim.opt.rtp:prepend(ts_runtime)
  end
  vim.opt.rtp:prepend(found_path)

  local ts_ok = pcall(vim.treesitter.language.inspect, "markdown")
  if not ts_ok then
    return nil
  end

  local ok, rm = pcall(require, "render-markdown")
  if not ok or type(rm) ~= "table" or type(rm.setup) ~= "function" then
    return nil
  end

  local config = {
    file_types = { "markdown" },
    -- Use conceallevel=2 while rendered so render-markdown.nvim enables per-cell
    -- pipe_table wrapping (`self.config.wrap and conceal.level > 1`); keep
    -- concealcursor="" so cursor/Visual lines reveal raw Markdown bytes.
    win_options = {
      conceallevel = { default = 0, rendered = 2 },
      concealcursor = { default = "", rendered = "" },
    },
    link = { enabled = false },
  }
  if type(opts) == "table" then
    for key, value in pairs(opts) do
      if key ~= "path" and key ~= "enabled" then
        config[key] = value
      end
    end
  end

  local setup_ok = pcall(rm.setup, config)
  if not setup_ok then
    return nil
  end
  rich_state.plugin = rm
  return rm
end

function M.apply_rich(buf, lines, opts)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local rm = load_render_markdown(opts)
  if not rm then
    M.apply(buf, lines)
    return false
  end
  vim.bo[buf].filetype = "markdown"
  -- This overlay owns its Neovim process. Keep inline Markdown visible: the
  -- stock highlights query conceals link destinations, but soft wrapping still
  -- reserves screen rows for their bytes. Block/table rendering stays enabled.
  -- Setting it again would only discard the parsed query.
  if not inline_highlights_set then vim.treesitter.query.set("markdown_inline", "highlights", [[
    (link_text) @markup.link.label
    (link_destination) @markup.link.url
    (code_span) @markup.raw
    (emphasis) @markup.italic
    (strong_emphasis) @markup.strong
  ]]) end
  inline_highlights_set = true
  local ts_ok = pcall(vim.treesitter.start, buf, "markdown")
  if not ts_ok then
    M.apply(buf, lines)
    return false
  end
  if type(rm.render) == "function" then
    pcall(rm.render, { buf = buf, event = "BufWinEnter" })
  end
  return true
end

-- Window options render-markdown.nvim sets while it draws. They belong to the window, so a
-- buffer drawn elsewhere needs them again in the window that shows it.
local function rendered_options(win, opts)
  local names = { conceallevel = true, concealcursor = true }
  if type(opts) == "table" and type(opts.win_options) == "table" then
    for name in pairs(opts.win_options) do names[name] = true end
  end
  local result = {}
  for name in pairs(names) do
    result[name] = vim.api.nvim_get_option_value(name, { scope = "local", win = win })
  end
  return result
end

-- The options to reuse, or nil if the plugin has not drawn in this window yet.
function M.drawn_options(win, opts)
  local options = rendered_options(win, opts)
  return options.conceallevel > 0 and options or nil
end

-- Parse the rest of the reply in short background steps, so the first jump far down does not
-- wait for it. Neovim stops by itself if the buffer goes away.
function M.parse_ahead(buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.treesitter.highlighter.active[buf] then return end
  local ok, parser = pcall(vim.treesitter.get_parser, buf, "markdown")
  if ok and parser then pcall(parser.parse, parser, true, function() end) end
end

-- Draw buf before a window shows it, as apply_rich() would in a window of this size.
-- style(win) sets the options that change the layout. on_done(options) gets the window
-- options to reuse ({} for the built-in renderer), or nil if the buffer is not ready.
function M.prepare(buf, lines, opts, size, style, on_done)
  local win = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 0, col = 0,
    width = size.width, height = size.height, hide = true, noautocmd = true })
  style(win)
  if not opts or not load_render_markdown(opts) then
    -- Cell widths depend on the 'wrap' of the current window: the list for a preview.
    if size.from_list then vim.wo[win].wrap = false end
    vim.api.nvim_win_call(win, function() M.apply(buf, lines) end)
    vim.api.nvim_win_close(win, true)
    on_done({})
    return
  end
  vim.wo[win].conceallevel = 0
  local rich = M.apply_rich(buf, lines, opts)
  -- The plugin draws in a scheduled callback; this one runs right after it.
  vim.schedule(function()
    local options
    if vim.api.nvim_win_is_valid(win) then
      options = rich and M.drawn_options(win, opts) or nil
      vim.api.nvim_win_close(win, true)
    end
    on_done(options)
  end)
end

-- Load the plugin, its parsers, and their queries with a small sample. The first reply then
-- needs no loading.
function M.warm_up(opts)
  if not opts or not load_render_markdown(opts) then return end
  local lines = { "# a", "- [b](c) `d`", "> e", "| f | g |", "| --- | --- |", "| 1 | 2 |", "```lua", "local h = 1", "```" }
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  M.prepare(buf, lines, opts, { width = 40, height = 10 }, function() end, function()
    if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
  end)
end

-- Show the raw text of the cursor line again, for a prepared buffer that is now current.
function M.refresh_rich(buf, opts)
  local rm = load_render_markdown(opts)
  if rm and type(rm.render) == "function" then
    pcall(rm.render, { buf = buf, event = "BufWinEnter", force = false })
  end
end

function M.headings(lines)
  local result = {}
  local fence
  for i, text in ipairs(lines) do
    local indent, run, rest = text:match("^( *)(`+)(.*)$")
    if not run then indent, run, rest = text:match("^( *)(~+)(.*)$") end
    local marker = run and #indent <= 3 and #run >= 3 and run:sub(1, 1)
    if fence then
      if marker == fence.char and #run >= fence.length and not rest:find("%S") then
        fence = nil
      end
    elseif marker and (marker ~= "`" or not rest:find("`", 1, true)) then
      fence = { char = marker, length = #run }
    else
      local padding, heading = text:match("^( *)(#+)[ \t]+")
      if not heading then padding, heading = text:match("^( *)(#+)$") end
      if heading and #padding <= 3 and #heading <= 6 then
        result[#result + 1] = i
      end
    end
  end
  return result
end

return M
