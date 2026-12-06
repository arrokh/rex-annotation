-- Self-contained truecolor theme for Rex Annotation (zero external dependencies).
-- Supports dark and light backgrounds and can be overridden via opts.theme.
local M = {}

M.palettes = {
  dark = {
    bg = "#161922",
    bg_alt = "#1c202c",
    bg_float = "#1d2230",
    bg_code = "#12151d",
    bg_inline_code = "#202738",
    bg_cursorline = "#202535",
    bg_visual = "#2a3b5c",
    bg_status = "#1b202d",
    border = "#38435a",
    fg = "#d0d7e3",
    fg_bright = "#edf2fa",
    fg_dim = "#8a94a8",
    comment = "#5f6b82",
    linenr = "#485269",
    accent = "#7aa2f7",
    cyan = "#7dcfff",
    teal = "#73daca",
    purple = "#bb9af7",
    amber = "#e0af68",
    coral = "#f7768e",
    quote = "#a9b1d6",
  },
  light = {
    bg = "#f8f9fc",
    bg_alt = "#eef1f7",
    bg_float = "#ffffff",
    bg_code = "#f0f3f9",
    bg_inline_code = "#e7ecf5",
    bg_cursorline = "#ebeef6",
    bg_visual = "#cfe0fc",
    bg_status = "#e8ecf4",
    border = "#c0c8d8",
    fg = "#24292f",
    fg_bright = "#11161d",
    fg_dim = "#57606a",
    comment = "#768390",
    linenr = "#8c959f",
    accent = "#2563eb",
    cyan = "#0284c7",
    teal = "#0f766e",
    purple = "#7c3aed",
    amber = "#b45309",
    coral = "#dc2626",
    quote = "#4b5563",
  },
}

function M.layer_background(background)
  local mode = background == "light" and "light" or "dark"
  return M.palettes[mode].bg
end

function M.apply(background)
  vim.o.termguicolors = true
  local mode = (background or vim.o.background) == "light" and "light" or "dark"
  local p = M.palettes[mode]
  local function hl(group, spec)
    vim.api.nvim_set_hl(0, group, spec)
  end

  -- Editor chrome
  hl("Normal", { fg = p.fg, bg = p.bg })
  hl("NormalNC", { fg = p.fg, bg = p.bg })
  hl("NormalFloat", { fg = p.fg, bg = p.bg_float })
  hl("FloatBorder", { fg = p.border, bg = p.bg_float })
  hl("FloatTitle", { fg = p.accent, bg = p.bg_float, bold = true })
  hl("CursorLine", { bg = p.bg_cursorline })
  hl("LineNr", { fg = p.linenr, bg = p.bg })
  hl("CursorLineNr", { fg = p.accent, bg = p.bg_cursorline, bold = true })
  hl("SignColumn", { bg = p.bg })
  hl("EndOfBuffer", { fg = p.bg, bg = p.bg })
  hl("Visual", { bg = p.bg_visual })
  hl("StatusLine", { fg = p.fg_dim, bg = p.bg_status })
  hl("StatusLineNC", { fg = p.comment, bg = p.bg_status })
  hl("WinBar", { fg = p.accent, bg = p.bg_alt, bold = true })
  hl("WinBarNC", { fg = p.fg_dim, bg = p.bg_alt })
  hl("WinSeparator", { fg = p.border, bg = p.bg })
  hl("VertSplit", { fg = p.border, bg = p.bg })
  hl("Comment", { fg = p.comment })
  hl("Special", { fg = p.purple })
  hl("String", { fg = p.teal })
  hl("Search", { fg = p.bg, bg = p.amber, bold = true })
  hl("CurSearch", { fg = p.bg, bg = p.coral, bold = true })
  hl("IncSearch", { fg = p.bg, bg = p.coral, bold = true })
  hl("Question", { fg = p.amber, bold = true })
  hl("WarningMsg", { fg = p.amber, bold = true })
  hl("ErrorMsg", { fg = p.coral, bold = true })
  hl("MoreMsg", { fg = p.teal, bold = true })
  hl("Title", { fg = p.accent, bold = true })
  hl("MatchParen", { fg = p.amber, bold = true, underline = true })

  -- Header help bar
  hl("RexAnnotateHeader", { fg = p.fg_dim, bg = p.bg_alt })
  hl("RexAnnotateHeaderTitle", { fg = p.accent, bg = p.bg_alt, bold = true })

  -- Markdown semantic highlights
  hl("RexMarkdownHeading", { fg = p.accent, bold = true })
  hl("RexMarkdownBold", { fg = p.fg_bright, bold = true })
  hl("RexMarkdownMarker", { fg = p.purple })
  hl("RexMarkdownQuote", { fg = p.quote, italic = true })
  hl("RexMarkdownCode", { bg = p.bg_code })
  hl("RexMarkdownInlineCode", { fg = p.teal, bg = p.bg_inline_code })
  hl("RexMarkdownLink", { fg = p.cyan, underline = true })
end

return M
