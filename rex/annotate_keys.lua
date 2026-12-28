-- Every key the plugin sets inside its views, by view, and the user's changes to them (the `keys` option).
-- The key help on screen comes from here too, so it always names the keys that work.
local K = {}

-- { action, default }; a default is one key or a list of keys, in Neovim notation.
local views = {
  { "reply", {
    { "comment", "<CR>" }, { "general", "c" }, { "yes", "<C-y>" }, { "no", "<C-n>" },
    { "next_heading", { "]]", "]h" } }, { "previous_heading", { "[[", "[h" } },
    { "next_note", "n" }, { "previous_note", "N" }, { "search_next", "\\n" }, { "search_previous", "\\N" },
    { "edit", "<C-e>" }, { "remove", "x" }, { "manage", "m" }, { "preview", "p" }, { "copy", "y" },
    { "insert", "<S-CR>" }, { "send", "<C-CR>" }, { "wrap", "<C-w>" }, { "list", "<Esc>" }, { "close", "q" },
  } },
  { "editor", { { "save", "<CR>" }, { "newline", "<S-CR>" }, { "yes", "<C-y>" }, { "no", "<C-n>" },
    { "quote_up", "<PageUp>" }, { "quote_down", "<PageDown>" }, { "cancel", "q" } } },
  { "preview", { { "send", "<C-CR>" }, { "insert", "<S-CR>" }, { "copy", "y" }, { "back", { "q", "<Esc>" } } } },
  { "notes", { { "edit", "<CR>" }, { "remove", "x" }, { "back", { "q", "<Esc>" } } } },
  { "replies", { { "open", "<CR>" }, { "manage", "m" }, { "preview", "p" }, { "send", "<C-CR>" },
    { "scroll_down", "<C-d>" }, { "scroll_up", "<C-u>" }, { "close", { "q", "<Esc>" } } } },
  { "bookmarks", { { "select", "<Space>" }, { "open", "<CR>" }, { "send", "<C-CR>" }, { "add", "a" }, { "edit", "e" },
    { "remove", "x" }, { "move_up", "<C-u>" }, { "move_down", "<C-d>" }, { "show_bookmarks", "1" },
    { "show_messages", "2" }, { "close", "q" }, { "clear", "<Esc>" } } },
  { "bookmark", { { "send", "<C-CR>" }, { "copy", "y" }, { "edit", "e" }, { "back", { "q", "<Esc>" } } } },
  { "bookmark_editor", { { "save", "<CR>" }, { "newline", "<S-CR>" }, { "cancel", "q" } } },
  -- Questions. All but remove are choices of Neovim's confirm(), which takes one character each.
  { "dialog", { { "remove", "x" }, { "keep", "k" }, { "discard", "d" }, { "cancel", "c" }, { "insert", "i" } } },
}

-- Other names for a key. A table, because Rex loads this file too and has no `vim`.
local aliases = { enter = "cr", ["return"] = "cr", ["C-m"] = "cr", ["C-["] = "esc", ["C-i"] = "tab", backspace = "bs",
  delete = "del", insert = "ins", lt = "<", bar = "|", bslash = "\\" }

-- One form for every name of a key: <Enter> is <C-m> and <C-a> is <C-A>. But x and X are two keys, as are <M-a> and <M-A>.
local function same(key)
  return (key:gsub("<([^<>]+)>", function(name)
    local held = {}
    while name:find("^%a%-.") do
      held[name:sub(1, 1):upper():gsub("A", "M")] = true
      name = name:sub(3)
    end
    if #name > 1 or held.C then
      name = name:lower()
    elseif held.S and name:find("%a") then
      name, held.S = name:upper(), nil
    end
    name = aliases[name] or name
    for _, modifier in ipairs({ "S", "M", "D", "C" }) do
      if held[modifier] then name = modifier .. "-" .. name end
    end
    name = aliases[name] or name
    return #name == 1 and name or "<" .. name .. ">"
  end))
end

local function is_one_key(key)
  return #key:gsub("<[^<>]+>", "x"):gsub("[\128-\191]", "") == 1
end

-- custom: { view = { action = key, list of keys, or false for none } }. Returns every view with lists of keys.
function K.resolve(custom)
  assert(custom == nil or type(custom) == "table", "keys must be a table")
  local resolved = {}
  for _, view in ipairs(views) do
    local name, changes = view[1], custom and custom[view[1]]
    assert(changes == nil or type(changes) == "table", "keys." .. name .. " must be a table")
    local actions, used = {}, {}
    for _, entry in ipairs(view[2]) do
      local action, value = entry[1], entry[2]
      local path = "keys." .. name .. "." .. action
      if changes and changes[action] ~= nil then value = changes[action] end
      if value == false then value = {} end
      actions[action] = type(value) == "table" and value or { value }
      for _, key in ipairs(actions[action]) do
        assert(type(key) == "string" and key:find("^%S+$"), path .. " must be a key, a list of keys, or false")
        local other = used[same(key)]
        assert(not other, path .. " uses " .. key .. ", which is also the key for " .. tostring(other))
        used[same(key)] = action
        assert(name ~= "dialog" or is_one_key(key), path .. " must be one key") -- The question reads only one.
      end
      assert(name ~= "dialog" or action == "remove" or #actions[action] == 1 and actions[action][1]:find("^%w$"),
        path .. " must be one letter or digit")
    end
    for action in pairs(changes or {}) do
      assert(actions[action], "Unknown action keys." .. name .. "." .. tostring(action))
    end
    resolved[name] = actions
  end
  for name in pairs(custom or {}) do assert(resolved[name], "Unknown view keys." .. tostring(name)) end
  return resolved
end

local current = K.resolve()

function K.use(custom)
  current = K.resolve(custom)
end

function K.map(buffer, modes, view, action, callback)
  local options = { silent = true, nowait = true, noremap = true }
  if type(callback) == "function" then options.callback, callback = callback, "" end
  for _, mode in ipairs(type(modes) == "table" and modes or { modes }) do
    for _, key in ipairs(current[view][action]) do
      -- A plain character must stay typeable.
      if mode ~= "i" or key:find("^<.+>$") then vim.api.nvim_buf_set_keymap(buffer, mode, key, callback, options) end
    end
  end
end

local modifiers = { C = "Ctrl", S = "Shift", A = "Alt", M = "Alt", D = "Cmd" }
local names = { cr = "Enter", esc = "Esc", space = "Space", tab = "Tab", bs = "Backspace", pageup = "PgUp",
  pagedown = "PgDn" }

-- "<C-CR>" as people read it: "Ctrl+Enter".
function K.label(key)
  local inner = key:match("^<(.+)>$")
  if not inner then return key end
  local label = ""
  while inner:find("^%a%-.") do
    label = label .. (modifiers[inner:sub(1, 1):upper()] or inner:sub(1, 1)) .. "+"
    inner = inner:sub(3)
  end
  return label .. (names[inner:lower()] or #inner == 1 and inner:upper() or inner)
end

-- The keys of one action, "q/Esc", or the first key of each of several, "Ctrl+Y/N". nil without any key.
function K.name(view, actions)
  local labels = {}
  if type(actions) == "string" then
    labels = vim.tbl_map(K.label, current[view][actions])
  else
    for _, action in ipairs(actions) do
      local key = current[view][action][1]
      if key then labels[#labels + 1] = K.label(key) end
    end
    local shared = labels[1] and labels[1]:match("^.+%+") or ""
    for index = 2, #labels do
      if shared ~= "" and labels[index]:sub(1, #shared) == shared then labels[index] = labels[index]:sub(#shared + 1) end
    end
  end
  return #labels > 0 and table.concat(labels, "/") or nil
end

-- For messages: "Press q or Esc".
function K.press(view, action)
  local labels = vim.tbl_map(K.label, current[view][action])
  return "Press " .. (#labels > 0 and table.concat(labels, " or ") or "the key for keys." .. view .. "." .. action)
end

-- Help entries: { { "send", "send" }, { { "yes", "no" }, "Yes/No" }, "/ search" }. Leaves out false, and actions without a key.
function K.hints(view, entries)
  local hints = {}
  for _, entry in ipairs(entries) do
    if type(entry) == "string" then
      hints[#hints + 1] = entry
    elseif entry and K.name(view, entry[1]) then
      hints[#hints + 1] = K.name(view, entry[1]) .. " " .. entry[2]
    end
  end
  return hints
end

-- Ask before something is removed. Every other key cancels.
function K.confirm_removal(what)
  vim.cmd.redraw()
  vim.api.nvim_echo({ { "Remove " .. what .. "? " .. (K.name("dialog", "remove") or "no key can")
    .. " confirm · any other key cancel", "Question" } }, false, {})
  local pressed = vim.fn.getcharstr()
  vim.api.nvim_echo({}, false, {})
  for _, key in ipairs(current.dialog.remove) do
    if pressed == vim.keycode(key) then return true end
  end
  return false
end

-- Neovim's confirm() with choices { { action, text }, ... }; the first is the default. True for the second.
function K.ask(message, choices)
  local lines = vim.tbl_map(function(choice)
    local key = current.dialog[choice[1]][1]
    local at = choice[2]:lower():find(key:lower(), 1, true)
    return at and choice[2]:sub(1, at - 1) .. "&" .. choice[2]:sub(at) or "&" .. key .. " " .. choice[2]
  end, choices)
  return vim.fn.confirm(message, table.concat(lines, "\n"), 1) == 2
end

function K.discard(message)
  return K.ask(message, { { "keep", "Keep editing" }, { "discard", "Discard" } })
end

return K
