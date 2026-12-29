-- Self-contained truecolor theme for Rex Annotation (zero external dependencies).
-- Supports dark and light backgrounds. opts.theme = "terminal" uses the terminal's own colors instead.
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

-- Terminal color numbers: 0-15 come from the terminal's theme. So can 232-255: Rex then runs them from the background to
-- the text color, in a light theme from light to dark. Without that they are fixed grays from black to white. So only
-- dim text on a dark background uses them, where both are readable. Whatever has no color here is as the terminal has it.
local terminal_base = { bg_alt = "NONE", bg_float = "NONE", bg_code = "NONE", bg_inline_code = "NONE", bg_status = "NONE",
  border = 8, accent = 4, cyan = 6, teal = 2, purple = 5, amber = 3, coral = 1 }
M.terminal_palettes = {
  dark = vim.tbl_extend("error", { fg_dim = 249, comment = 246, linenr = 246, quote = 250 }, terminal_base),
  light = vim.tbl_extend("error", { comment = 8, linenr = 8 }, terminal_base),
}

local from_terminal = false

function M.use(name)
  assert(name == nil or name == "bundled" or name == "terminal", 'theme must be "bundled" or "terminal"')
  from_terminal = name == "terminal"
end

function M.layer_background(background)
  local mode = background == "light" and "light" or "dark"
  return M.palettes[mode].bg
end

function M.apply(background)
  vim.o.termguicolors = not from_terminal
  vim.opt.fillchars:append({ eob = " " }) -- Without a known background, "~" cannot be hidden by its color.
  local mode = (background or vim.o.background) == "light" and "light" or "dark"
  local p = (from_terminal and M.terminal_palettes or M.palettes)[mode]
  local function hl(group, spec)
    if from_terminal then spec.ctermfg, spec.ctermbg, spec.fg, spec.bg = spec.fg, spec.bg, nil, nil end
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
  if from_terminal then -- Swapped colors are readable in every theme; a gray background is not.
    hl("CursorLine", { underline = true })
    hl("Visual", { reverse = true })
    hl("Search", { fg = p.amber, reverse = true, bold = true })
    hl("CurSearch", { fg = p.coral, reverse = true, bold = true })
    hl("IncSearch", { fg = p.coral, reverse = true, bold = true })
    vim.o.cursorlineopt = "number,screenline" -- Do not underline all of a long wrapped line.
  end
  hl("Question", { fg = p.amber, bold = true })
  hl("WarningMsg", { fg = p.amber, bold = true })
  hl("ErrorMsg", { fg = p.coral, bold = true })
  hl("MoreMsg", { fg = p.teal, bold = true })
  hl("Title", { fg = p.accent, bold = true })
  hl("MatchParen", { fg = p.amber, bold = true, underline = true })

  -- Header help bar
  hl("RexAnnotateHeader", { fg = p.fg_dim, bg = p.bg_alt })
  hl("RexAnnotateHeaderTitle", { fg = p.accent, bg = p.bg_alt, bold = true })

  -- Reply and bookmark tables
  hl("RexTableHeader", { fg = p.accent, bg = p.bg_alt, bold = true })
  hl("RexTableRule", { fg = p.border })

  -- Keyboard hints: no background, so they fit both the lists and the help bar
  hl("RexHintKey", { fg = p.accent, bold = true })
  hl("RexHintAction", { fg = p.fg_dim })
  hl("RexHintRule", { fg = p.border })

  -- Markdown semantic highlights (fallback renderer)
  hl("RexMarkdownHeading", { fg = p.accent, bold = true })
  hl("RexMarkdownBold", { fg = p.fg_bright, bold = true })
  hl("RexMarkdownMarker", { fg = p.purple })
  hl("RexMarkdownQuote", { fg = p.quote, italic = true })
  hl("RexMarkdownCode", { bg = p.bg_code })
  hl("RexMarkdownInlineCode", { fg = p.teal, bg = p.bg_inline_code })
  hl("RexMarkdownLink", { fg = p.cyan, underline = true })

  -- Treesitter Markdown highlights (for optional render-markdown.nvim)
  hl("@markup.heading", { fg = p.accent, bold = true })
  hl("@markup.heading.1.markdown", { fg = p.accent, bold = true })
  hl("@markup.heading.2.markdown", { fg = p.cyan, bold = true })
  hl("@markup.heading.3.markdown", { fg = p.purple, bold = true })
  hl("@markup.heading.4.markdown", { fg = p.teal, bold = true })
  hl("@markup.heading.5.markdown", { fg = p.amber, bold = true })
  hl("@markup.heading.6.markdown", { fg = p.fg_dim, bold = true })
  hl("@markup.strong", { fg = p.fg_bright, bold = true })
  hl("@markup.italic", { fg = p.fg_bright, italic = true })
  hl("@markup.strikethrough", { fg = p.comment, strikethrough = true })
  hl("@markup.raw", { fg = p.teal, bg = p.bg_inline_code })
  hl("@markup.raw.block", { fg = p.fg, bg = p.bg_code })
  hl("@markup.link", { fg = p.cyan })
  hl("@markup.link.label", { fg = p.cyan, underline = true })
  hl("@markup.link.url", { fg = p.comment })
  hl("@markup.list", { fg = p.purple })
  hl("@markup.quote", { fg = p.quote, italic = true })
  hl("@punctuation.special.markdown", { fg = p.purple })

  -- render-markdown.nvim highlights
  local h1_bg = from_terminal and p.bg_alt or mode == "dark" and "#1d2740" or "#dbeafe"
  local h2_bg = from_terminal and p.bg_alt or mode == "dark" and "#192a38" or "#e0f2fe"
  local h3_bg = from_terminal and p.bg_alt or mode == "dark" and "#252038" or "#ede9fe"
  local h4_bg = from_terminal and p.bg_alt or mode == "dark" and "#182b2b" or "#ccfbf1"
  hl("RenderMarkdownH1", { fg = p.accent, bold = true })
  hl("RenderMarkdownH1Bg", { fg = p.accent, bg = h1_bg, bold = true })
  hl("RenderMarkdownH2", { fg = p.cyan, bold = true })
  hl("RenderMarkdownH2Bg", { fg = p.cyan, bg = h2_bg, bold = true })
  hl("RenderMarkdownH3", { fg = p.purple, bold = true })
  hl("RenderMarkdownH3Bg", { fg = p.purple, bg = h3_bg, bold = true })
  hl("RenderMarkdownH4", { fg = p.teal, bold = true })
  hl("RenderMarkdownH4Bg", { fg = p.teal, bg = h4_bg, bold = true })
  hl("RenderMarkdownH5", { fg = p.amber, bold = true })
  hl("RenderMarkdownH5Bg", { fg = p.amber, bg = p.bg_alt, bold = true })
  hl("RenderMarkdownH6", { fg = p.fg_dim, bold = true })
  hl("RenderMarkdownH6Bg", { fg = p.fg_dim, bg = p.bg_alt, bold = true })
  hl("RenderMarkdownCode", { bg = p.bg_code })
  hl("RenderMarkdownCodeBorder", { fg = p.border, bg = p.bg_code })
  hl("RenderMarkdownCodeInline", { fg = p.teal, bg = p.bg_inline_code })
  hl("RenderMarkdownCodeFallback", { fg = p.fg_dim, bg = p.bg_code })
  hl("RenderMarkdownBullet", { fg = p.purple })
  hl("RenderMarkdownDash", { fg = p.border })
  hl("RenderMarkdownQuote", { fg = p.quote })
  hl("RenderMarkdownQuote1", { fg = p.accent })
  hl("RenderMarkdownQuote2", { fg = p.cyan })
  hl("RenderMarkdownQuote3", { fg = p.purple })
  hl("RenderMarkdownTableHead", { fg = p.accent, bold = true })
  hl("RenderMarkdownTableRow", { fg = p.border })
  hl("RenderMarkdownTableFill", { fg = p.bg })
  hl("RenderMarkdownUnchecked", { fg = p.comment })
  hl("RenderMarkdownChecked", { fg = p.teal, bold = true })
  hl("RenderMarkdownTodo", { fg = p.amber, bold = true })
end

return M
