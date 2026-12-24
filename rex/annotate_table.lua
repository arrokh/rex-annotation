-- Table rows for the reply picker and the bookmarks lists: fixed columns, then
-- one last column that uses the rest of the window.
local M = {}
local RULE = " │ "
local namespace = vim.api.nvim_create_namespace("rex-annotate-table")

-- Cut text to a display width and mark the cut. Wide characters count as two cells.
function M.truncate(text, width)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  local cut = vim.fn.strcharpart(text, 0, width - 1, 1)
  while vim.fn.strdisplaywidth(cut) > width - 1 do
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
    local padding = string.rep(" ", column.width - vim.fn.strdisplaywidth(cell))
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

return M
