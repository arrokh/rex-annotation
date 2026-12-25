-- Neovim side of scripts/bench-interactions.py: open one view on fixed data, without Rex or an agent.
local root = assert(vim.env.REX_BENCH_ROOT)
local mode = vim.env.REX_BENCH_MODE:match("^%S+") -- "rich list" -> "rich"
local state = assert(vim.env.REX_BENCH_STATE)

local function reply_text(index)
  local out = { "# Reply " .. index .. " about the *release* plan", "" }
  -- Mostly short replies, and every fifth one long, like a real conversation.
  local sections = index % 5 == 0 and 14 or 3
  for section = 1, sections do
    vim.list_extend(out, {
      "## Section " .. section .. " — `module_" .. section .. "`", "",
      "The **reader** checks [the guide](https://example.test/docs/" .. section .. ") first. Then it opens `config.lua`, "
        .. "reads each value, and reports a problem with the line number so that you can find it again quickly.", "",
      "- First item with `code` and **bold** text", "- Second item", "  - Nested item with [a link](https://example.test)",
      "1. Ordered step", "2. Another step", "",
      "> A quoted remark that explains the reason.", "",
      "| Name | Value | Notes |", "| --- | ---: | --- |",
      "| alpha | " .. section .. " | first **row** |", "| beta | 200 | second `row` with more words |",
      "| gamma | 3 | third |", "",
      "```lua", "local value = compute(" .. section .. ")", "for i = 1, 10 do", "  print(i, value) -- comment", "end", "```", "",
    })
  end
  return table.concat(out, "\n")
end

local target = { session_id = "session:bench", block_id = "block:bench", render_markdown = mode ~= "plain" }
local services = { copy = function() end, insert = function() end, send = function() end,
  insert_requires_confirmation = false, quit = function() vim.cmd("qa!") end }

if mode == "floor" then
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(reply_text(20), "\n", { plain = true }))
  vim.wo.number, vim.wo.cursorline, vim.wo.wrap, vim.wo.linebreak = true, true, true, true
elseif mode == "bookmarks" then
  local messages = {}
  for index = 1, 25 do
    messages[index] = { id = "m" .. index, text = reply_text(index), timestamp = "2026-12-01T10:00:00Z" }
  end
  dofile(root .. "/rex/bookmarks_view.lua").start(target, {
    messages = function() return { agent = "Pi", folder = "~/bench", messages = messages } end,
    send = function() end,
  })
else
  local replies = {}
  for index = 1, 25 do
    replies[index] = { id = "reply-id-" .. index, text = reply_text(index), timestamp = "2026-12-01T10:00:00Z" }
  end
  local view = dofile(root .. "/rex/annotate_view.lua")
  target.summary = false
  view.pick_replies(replies, target, services, "Pi", "bench", state,
    { show_preview = true, last_message = { afterReplies = 20 }, folder = "~/bench" })
end
