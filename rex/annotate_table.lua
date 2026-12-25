-- Table rows for the reply picker and the bookmarks lists: fixed columns, then
-- one last column that uses the rest of the window. Also the keyboard hints above them.
local M = {}
local RULE = " │ "
local namespace = vim.api.nvim_create_namespace("rex-annotate-table")
local hint_namespace = vim.api.nvim_create_namespace("rex-annotate-hints")

-- Cut text to a display width and mark the cut. Wide characters count as two cells.
function M.truncate(text, width)
  if vim.api.nvim_strwidth(text) <= width then return text end
  local cut = vim.fn.strcharpart(text, 0, width - 1, 1)
  while vim.api.nvim_strwidth(cut) > width - 1 do
    cut = vim.fn.strcharpart(cut, 0, vim.fn.strchars(cut, 1) - 1, 1)
  end
  return cut .. "…"
end

-- columns: { { width = n, align = "right" | nil }, ... } for every cell but the last.
function M.row(columns, cells)
  local parts = {}
  for index, column in ipairs(columns) do
    -- decorate() finds the rules by their character, so keep it out of the fixed cells.
    local cell = M.truncate((cells[index]:gsub("│", "|")), column.width)
    local padding = string.rep(" ", column.width - vim.api.nvim_strwidth(cell))
    parts[index] = column.align == "right" and padding .. cell or cell .. padding
  end
  parts[#columns + 1] = cells[#columns + 1]
  return table.concat(parts, RULE)
end

-- Style rows first..last (1-based). header is the row number of the column names.
function M.decorate(buffer, columns, first, last, header)
  vim.api.nvim_buf_clear_namespace(buffer, namespace, first - 1, last)
  for index, line in ipairs(vim.api.nvim_buf_get_lines(buffer, first - 1, last, false)) do
    local row, from = first + index - 2, 1
    if row + 1 == header then
      vim.api.nvim_buf_set_extmark(buffer, namespace, row, 0, { line_hl_group = "RexTableHeader" })
    end
    for _ = 1, #columns do
      local start, stop = line:find("│", from, true)
      if not start then break end
      vim.api.nvim_buf_set_extmark(buffer, namespace, row, start - 1, { end_col = stop, hl_group = "RexTableRule" })
      from = stop + 1
    end
  end
end

-- Neovim marks the cut of the last column at the window edge. The full text stays
-- in the buffer, so it follows a resize and / still finds it.
function M.window(win)
  vim.wo[win].wrap = false
  vim.wo[win].number = false
  vim.wo[win].cursorline = true
  vim.wo[win].list = true
  vim.wo[win].listchars = "tab:  ,extends:…,precedes:…"
end

-- Break text at the window width, by display cells.
function M.wrap_cells(text, width)
  local result, line = {}, ""
  for index = 0, vim.fn.strchars(text) - 1 do
    local char = vim.fn.strcharpart(text, index, 1)
    if line ~= "" and vim.api.nvim_strwidth(line .. char) > width then
      result[#result + 1], line = line, ""
    end
    line = line .. char
  end
  result[#result + 1] = line
  return result
end

-- Lines that show one short text in the middle of an empty area.
function M.centered(text, width, height)
  local lines = {}
  for row = 1, math.max(1, height) do lines[row] = "" end
  lines[math.ceil(#lines / 2)] = string.rep(" ", math.max(0, math.floor((width - vim.api.nvim_strwidth(text)) / 2))) .. text
  return lines
end

-- Hints are "key action" strings. Return wrapped lines of { text, highlight } chunks.
function M.hint_lines(hints, width)
  local lines, line, used = {}, {}, 0
  for _, hint in ipairs(hints) do
    local cells = vim.api.nvim_strwidth(hint)
    if used > 0 and used + 3 + cells > width then
      lines[#lines + 1], line, used = line, {}, 0
    end
    if used > 0 then
      line[#line + 1] = { " · ", "RexHintRule" }
      used = used + 3
    end
    if cells > width then -- Only in a tiny pane: keep the whole hint readable.
      for index, part in ipairs(M.wrap_cells(hint, width)) do
        if index > 1 then lines[#lines + 1], line = line, {} end
        line[#line + 1] = { part, "RexHintAction" }
        used = vim.api.nvim_strwidth(part)
      end
    else
      local key, action = hint:match("^(%S+)(.*)$")
      line[#line + 1] = { key, "RexHintKey" }
      line[#line + 1] = { action, "RexHintAction" }
      used = used + cells
    end
  end
  lines[#lines + 1] = line
  return lines
end

function M.chunk_text(chunks)
  return table.concat(vim.tbl_map(function(chunk) return chunk[1] end, chunks))
end

function M.mark_chunks(buffer, mark_namespace, row, chunks)
  local column = 0
  for _, chunk in ipairs(chunks) do
    vim.api.nvim_buf_set_extmark(buffer, mark_namespace, row, column,
      { end_col = column + #chunk[1], hl_group = chunk[2] })
    column = column + #chunk[1]
  end
end

-- Draw hints on the first buffer line. Further lines are virtual, so list rows keep
-- their numbers at every width. Returns how many screen lines the hints use.
function M.set_hints(buffer, win, hints)
  local lines = M.hint_lines(hints, math.max(1, vim.api.nvim_win_get_width(win)))
  vim.api.nvim_buf_clear_namespace(buffer, hint_namespace, 0, -1)
  vim.bo[buffer].modifiable = true
  vim.api.nvim_buf_set_lines(buffer, 0, 1, false, { M.chunk_text(lines[1]) })
  vim.bo[buffer].modifiable = false
  M.mark_chunks(buffer, hint_namespace, 0, lines[1])
  if #lines > 1 then
    vim.api.nvim_buf_set_extmark(buffer, hint_namespace, 0, 0, { virt_lines = vim.list_slice(lines, 2) })
  end
  return #lines
end

-- A list that is still being read: room for the hints, the column names, then the text in the middle.
-- The rows later take the same places, so nothing above them moves.
function M.loading_lines(win, hints, names, text)
  local width = vim.api.nvim_win_get_width(win)
  local above = #M.hint_lines(hints, math.max(1, width)) + 1
  return vim.list_extend({ "", names }, M.centered(text, width, vim.fn.getwininfo(win)[1].height - above))
end

function M.clear_hints(buffer)
  vim.api.nvim_buf_clear_namespace(buffer, hint_namespace, 0, -1)
end

return M
