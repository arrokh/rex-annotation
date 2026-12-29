# Rex Annotation

[![Checks on main](https://github.com/arrokh/rex-annotation/actions/workflows/ci.yml/badge.svg?branch=main&event=push)](https://github.com/arrokh/rex-annotation/actions/workflows/ci.yml?query=branch%3Amain)

**Quote a coding agent’s reply and give feedback on the exact lines, without leaving Rex.**

Say an agent proposes a migration. Select the line that says “drop the old table,”
add “keep it until the backfill is verified,” and insert the quote and comment
into the original conversation’s draft. You can review the draft before sending.

Rex Annotation is a keyboard-first plugin for [Rex](https://www.superlogical.com/rex)
on **macOS**. It opens a Neovim annotation pane with a self-contained theme and
supports **Antigravity (`agy`), OpenCode (`opencode`), Pi, Codex CLI, and Claude Code (including CUX)**.
Other terminal panes support copy-only annotation.
A shared local bookmarks panel is also available with **Command+Shift+B** or **Ctrl+S, then b**.

[Quick start](#quick-start) · [Amber setup](#amber-plugin-manager) · [Usage](docs/usage.md) · [Troubleshooting](docs/setup.md#common-fixes) · [All docs](docs/README.md)

![Rex Annotation demo: open a Claude Code reply, comment on a line and on the whole reply, preview the feedback, insert it into the chat, and send it](docs/assets/rex-annotation-demo.gif)

Recorded in Rex with the default keys. The projects, the agent, and its replies are made up; no model request is made.
The pane is wider than the default here (`bounds = { width = 0.8, height = 0.75 }`).

## Amber plugin manager

Add to `~/.config/rex/init.lua` inside `amber.setup({ plugins = { ... } })`:

```lua
{
  "arrokh/rex-annotation", -- or your fork
  build = "python3 scripts/install.py --hooks-only",
  opts = {
    key = "ctrl+h>r",          -- string, list of chords, or false
    auto_open_latest = true,   -- open the newest reply immediately (Esc returns to picker)
    heading = nil,             -- custom top heading, or false to omit
    keys = nil,                -- your own keys inside the views; see docs/usage.md#change-the-keys
    init = nil,                -- full path of a Lua file for your own keys or plugins, run once the view is drawn (local sessions only). Keep it small and load plugins inside the mapping: keys wait until it is done
    strip_file_urls = true,    -- simplify [label](file://...) links in quoted replies
    bounds = { width = 0.5, height = 0.7 }, -- centered overlay size as fractions of the Rex window (or { x, y, w, h })
    theme = "bundled",         -- "terminal": use the colors of your Rex theme
    background = "#161922",    -- floating layer backdrop matching the bundled theme
    render_markdown = true,    -- auto-use local render-markdown.nvim if installed (falls back to built-in highlighter; false to disable)
    summary = true,            -- async 1-line picker summaries via /usr/bin/fm (or { cmd = { ... } }, or false)
    ios_placement = "tab",     -- iPhone/iPad: "tab" (default) or "overlay" (Mac-style floating pane, full width)
    debug = false,             -- true: log which pane each open targeted to ~/.local/state/rex-annotation/debug.log
  },
}
```

Then run `amber install` (which also wires detected agent hooks via `--hooks-only` without touching `init.lua`).
After an update that adds a shortcut, change any comment in `init.lua` and run `rex config reload`;
see [shortcuts after an upgrade](docs/setup.md#shortcuts-after-an-upgrade).

## Quick start

1. Install **Rex with its `rex` CLI**, **Homebrew**, and **one supported agent**.
   See [requirements and supported versions](docs/setup.md#required-tools).
2. Run these commands (or install via [Amber](#amber-plugin-manager) above).
   Homebrew installs the plugin, Python, and Neovim; `rex-annotation install`
   configures Rex and the supported agents it finds on PATH.

   ```sh
   brew tap arrokh/rex-annotation https://github.com/arrokh/rex-annotation &&
   brew install arrokh/rex-annotation/rex-annotation &&
   rex-annotation install &&
   rex-annotation status
   ```

3. Open Rex and start `agy`, `opencode`, `pi`, `codex`, `claude`, or `cux` in a pane.
   Once it has a reply, press your trigger key (default **Ctrl+S, then o**, or your configured `opts.key`).
4. The newest reply opens immediately. Press **`Esc`** to open the Reply Picker
   with live Markdown preview (`Ctrl+D` / `Ctrl+U` scrolls preview; `Esc` again closes).
   On macOS, `/usr/bin/fm` asynchronously replaces generic first-line excerpts with cached one-line summaries.
5. Navigate Markdown headings with **`]]`** / **`[[`** (or **`]h`** / **`[h`**; works in Visual mode too: `V]]`).
6. Press `v` or `V` to select text, then **Enter** to comment — or press **`c`** for an unquoted general comment.
   Press **Enter** again to save. Use `p` to preview, `y` to copy, **Shift+Enter** to insert without
   submitting, or **Ctrl+Enter** to send immediately.

[Install from source](docs/setup.md#source-checkout) · [Upgrade](docs/homebrew.md#install-or-upgrade) · [Full key reference](docs/usage.md#key-reference)

## Where to go next

| I want to… | Go to |
| --- | --- |
| Check what setup changes or remove it | [Setup and troubleshooting](docs/setup.md) |
| Set up a specific agent | [Agent guides](integrations/README.md#choose-an-agent) |
| Reuse text across agent panes | [Shared bookmarks](docs/usage.md#shared-bookmarks) |
| Understand what stays local and where feedback goes | [Privacy and limits](docs/usage.md#privacy-and-limits) |
| Compare other review tools | [Related projects](docs/related-tools.md): [Herdr Annotate](https://github.com/plannotator/herdr-annotate), [Plannotator](https://github.com/backnotprop/plannotator), [Plannotator TUI](https://github.com/plannotator/plannotator-tui) |
| Find or list Rex plugins | [Rex Plugins](https://rexplugins.dev/) · [Get listed](https://rexplugins.dev/#get-listed) |

[Report a bug](https://github.com/arrokh/rex-annotation/issues/new?template=bug_report.md) · [Contribute](docs/CONTRIBUTING.md) · [Security](docs/SECURITY.md) · [Changelog](CHANGELOG.md) · [Releases](https://github.com/arrokh/rex-annotation/releases) · [MIT license](LICENSE)
