-- Amber / standard Lua module entry point for rex-annotation
local src = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = assert(src:match("^(.*)[/\\]lua[/\\]rex%-annotation[/\\]init%.lua$"), "Missing rex-annotation root directory")
return assert(loadfile(root_dir .. "/rex/annotate.lua"))("module")
