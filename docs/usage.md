# Usage, privacy, and limits

[Project README](../README.md) · [Documentation](README.md) · [Setup](setup.md)

[Workflow](#annotate-a-reply) · [Bookmarks](#shared-bookmarks) ·
[Keys](#key-reference) · [Insert or Send](#insert-versus-send) ·
[Privacy](#privacy-and-limits)

## Annotate a reply

1. Start your agent normally in a Rex pane after [setup](setup.md).
2. In the pane with the reply, press **Command+Shift+O** or **Ctrl+S, then o**.
   You can also use the Rex palette action **Annotate**, listed under
   **rex-annotation** with **Bookmark**. On iPad, use the palette if the
   shortcuts do nothing there.
3. Use `j`/`k` or `/` search, then **Enter** to open a reply. Newest replies are
   first. The list is a table: relative time, number of saved notes, and a preview
   of the reply. A preview that does not fit ends with `…`. Press
   **Esc** in a reply to return to the list without losing saved notes.
   The **Last opened** divider sits just above the reply that was newest the
   previous time you opened this conversation’s picker. It is not selectable.
   The marker stays put when you go back from a reply. It only updates when
   you open a new annotation pane, and is hidden if that reply is unavailable.
   The **Your last message** divider shows where the last message you typed
   sits among the replies: replies above it answer that message. It shows how
   long ago you sent it, such as `── Your last message · 5m ──`. It sits at the
   top when the agent has not answered yet. Agent-inserted text, such as task
   notifications, slash-command output, and interrupt markers, does not count.
   In Claude Code, a slash command the agent receives, such as a skill, counts
   and is shown as you typed it (`/implement the plan`). Built-in commands
   that run locally, such as `/model` or `/clear`, do not count.
   The list's title bar shows the pane's folder, so you can check the target.
4. Select a quote with `v` or `V`, then **Enter** to write a comment. Without a
   selection, Enter uses the current logical line, including a hard newline
   when one exists.
5. The comment editor shows the exact quote above the editable text. Save with
   **Enter** (`Shift+Enter` adds a newline), or use **Ctrl+Y** / **Ctrl+N** to save `Yes` / `No` without
   typing. These only save a note; they do not send it. Saved quotes and note
   labels use muted sage for `Yes`, rose for `No`, and slate blue for other
   comments. Vim’s active selection keeps its own highlight.
6. Preview with `p`, copy with `y`, insert with `Shift+Enter`, or Send with `Ctrl+Enter`.
   After a Send, the floating pane minimizes at once and closes 500 ms later. A tab of its
   own, as on iPad, just closes.

Reply detail styles Markdown headings, lists, quotes, fenced code, simple inline formatting, and pipe tables. In Normal mode, supported inline delimiters and link destinations are hidden for reading. Visual mode reveals them on the active line; annotations still quote the original Markdown.

On Mac, the pane opens centered at half the Rex window’s width, like one pane in an
even side-by-side split, regardless of the source pane’s width. Resize or
maximize it in Rex and the UI adjusts to the available space. On iPhone and
iPad, annotations and bookmarks open in a dedicated **Annotations** or
**Bookmarks** tab by default, because typing did not reach a floating pane
there. Set `ios_placement = "overlay"` to try the Mac-style floating pane at
full width instead. The plugin then asks the iPad app to show the pane's tab
again, so the keyboard moves into the new pane, and takes focus back up to twice
if the app returns it to the old pane within the first second. If typing still
goes to the old pane, tap the floating pane once. The help header wraps
without changing the reply text or quote positions. Closing it
restores source focus only if you have not deliberately moved elsewhere.

On iPad, a view opens for the pane the iPad shows. Rex gives a shortcut the
pane focused on the server, and switching tabs on the iPad does not move that
focus. So the plugin uses the panes the iPad has claimed to display. If the
iPad holds panes in several tabs, it picks the tab the iPad showed last. In a
split tab, it picks the pane you last tapped.

If a view is already open for the pane, the shortcut brings it back instead of
opening a second one, so its unsent notes stay.

### Diagnose which pane a shortcut targeted

Set `debug = true` in the plugin options. Each open then appends one line to
`$XDG_STATE_HOME/rex-annotation/debug.log` (default: `~/.local/state`), in a
`0600` file. A line holds the launch origin (key, palette, or API), client
platform, target pane and tab, and the active tab and focused pane when the
shortcut ran. On iPad it also holds the pane Rex gave (`server_block_id`) and
how the target was chosen (`pane_from`: `ipad` for the one tab the iPad holds,
`ipad-latest` for the tab it showed last, `server` for Rex's pane). It holds
IDs and labels only, never reply or message text.
When the log reaches 1 MiB, it moves to `debug.log.1` and a new log starts.
Delete both files when you are done.

## What feedback looks like

For example, select a line in an agent’s plan and add a comment. Press `p`
to review the Markdown before inserting it:

```markdown
# Terminal annotations

> Drop the old table after the migration.

Feedback: Keep it until the backfill is verified.
```

To add more feedback, select another quote or press **Esc** to choose a
different reply. Saved notes stay in the pane. The picker shows `[1 note]` or
`[2 notes]` beside replies with saved notes. Preview, copy, insert, and Send
use the combined draft. When there are notes on multiple replies, the draft
groups them newest first; reply numbers refer to positions in the picker (the
newest reply is 1). Closing the pane warns about feedback that has not been copied or delivered.

## Manage notes

Press `m` in the picker or in any reply to see all notes in this pane, grouped
by reply in newest-first order. `p` previews the same combined feedback.
Move with `j` / `k` and press **Enter** to edit. The original quote stays
visible and cannot be edited. Save with **Enter** to return to the note list
without losing your place. Press `x`, then `x` to remove the selected note;
`q` or Esc cancels the confirmation. Outside confirmation, `q` or Esc returns
to the screen you opened the note list from.

## Shared bookmarks

From any supported coding-agent pane on the same Rex host, press
**Command+Shift+B** or **Ctrl+S, then `b`**.
The panel is shared by Pi, Codex CLI, Claude Code/CUX, and other supported agents.
Opening it does not read the active agent's transcript. Move with `j`/`k`, search with
`/`, press **Enter** to view, `a` to create, `e` to edit, and `x` then `x` to
confirm removal. Press `q`/Esc to close or go back. The table shows when each
bookmark was last edited, its title, and the start of its text. Text that does not
fit ends with `…`. Search matches the shown title and the body preview. In a bookmark, `y` copies its text on Mac; clipboard copy
is unavailable from iPhone/iPad.

Press **Ctrl+Enter** on a bookmark, in the list or its detail view, to send its
full text to the agent in the pane you opened the panel from. It pastes the text
and submits it at once, like Send in Annotate, then closes the panel. If it
fails, the panel stays open and the status line shows the reason; see
[When delivery fails](#when-delivery-fails).

Press `Space` to select more than one bookmark, or `V`, move, and `Space` for a
range. **Ctrl+Enter** in the list then sends all of them as one message, from the
top of the list to the bottom with a blank line between them. `x` then `x` removes
them together. Press Esc to clear the selection.

Press `Ctrl+U` or `Ctrl+D` to move the bookmark, or all selected ones, up or down one
place. The order is saved for every panel: an edited bookmark then keeps its place, and
new ones go on top. Until you move one, the latest edit comes first.

Press `2` to list the latest 25 messages you typed in the current pane's
conversation, newest first; press `1` to return to bookmarks. Only `2` reads the agent's
transcript, each time you show the list. Select a message and press **Enter**: confirm or
change the title (its first line), edit the text, then save it as a normal
bookmark. The list returns to your messages so you can save another. Very long
messages are cut to 256 KiB and marked `[cut]`. If the conversation has older
messages, the status line says so. Saved bookmarks have no such limit. A pane
without a supported agent shows a notice instead.

Create and edit use a title prompt followed by a text editor. **Enter** saves;
**Shift+Enter** adds a newline. `q` cancels and asks before discarding edits.
Changes are saved immediately. Another panel shows them when it opens or gets
focus again; a focused message list also reads new messages. If another panel changed a bookmark while it was being edited or removed,
the stale operation is refused; reopen the panel and retry against the current
version.

Bookmarks are stored on the Rex host at
`$XDG_DATA_HOME/rex-annotation/bookmarks.json` (default:
`~/.local/share/rex-annotation/bookmarks.json`). The store is private to the
local user and is not synced between hosts.

## Key reference

| Where | Key | Action |
| --- | --- | --- |
| Rex bookmark panel | `Command+Shift+B`, or `Ctrl+S`, then `b` | Open shared bookmarks from a supported agent pane |
| Bookmark list | `j` / `k`, `/`, Enter | Move, search, and view a bookmark |
| Bookmark list | `Space`, or `V` and `Space` | Select or unselect one bookmark / a range; Esc clears the selection |
| Bookmark list | `a`, `e`, `x` then `x` | Create, edit, or confirm removal (of all selected bookmarks) |
| Bookmark list | `Ctrl+U` / `Ctrl+D` | Move the bookmark, or all selected ones, up / down |
| Bookmark list | `1` / `2` | Show bookmarks / the messages you typed in this pane |
| Bookmark list and detail | `Ctrl+Enter` | Send the bookmark, or all selected ones, immediately to the agent in the source pane |
| Messages | Enter | Save the selected message as a bookmark after editing it |
| Bookmark detail | `y`, `e`, `q` / Esc | Copy text, edit, or return to list (`y` is Mac only) |
| Bookmark editor | Enter / Shift+Enter, `q` | Save / add a newline; cancel with a discard check |
| Reply picker | `j` / `k`, `/`, Enter | Move, search, and open a reply |
| Reply picker | `p` | Preview the combined draft; `q` / Esc returns to the picker |
| Reply picker | `Ctrl+Enter` | Send the combined draft immediately if there are annotations |
| Reply picker | `m` | Open the note list across all replies |
| Reply view | `hjkl`, `w` / `b`, `/` | Native Vim movement and search |
| Reply view | `Ctrl+W` | Toggle line wrapping on/off |
| Reply view | `Esc` | Return to the reply list and keep saved notes |
| Reply view | `v` / `V`, then Enter | Comment on characters / logical lines |
| Reply view | Enter without a selection | Comment on the current logical line |
| Reply view (Normal mode) | `Ctrl+Y` / `Ctrl+N` | Save `Yes` / `No` on the current logical line without opening the editor or sending |
| Comment editor | `Enter` / `Shift+Enter` | Save comment / add a newline in Insert mode |
| Comment editor | `Ctrl+Y` / `Ctrl+N` | Save `Yes` / `No` in place of the editor text |
| Comment editor | `PgUp` / `PgDn` | Scroll the read-only quote |
| Comment editor | Esc, then `q` | Cancel; confirm before discarding edits |
| Reply view | `n` / `N` | Jump to the next / previous annotation; wraps at the ends |
| Reply view | `\n` / `\N` | Repeat the last Vim search in the same / opposite direction |
| Reply view | `Ctrl+E` | Edit the annotation you jumped to or the one under the cursor |
| Reply view (Normal mode) | `x`, then `x` | Remove the newest annotation on the current logical line. Press `q` or Esc to cancel |
| Reply view | `m` | Open the note list across all replies |
| Note list | `j` / `k`, `Enter`, `x`, `q` / Esc | Move, edit, request removal, or go back |
| Reply view | `p` | Preview the exact Markdown; `q` / Esc returns |
| Reply view | `y` | Copy the Markdown to the macOS clipboard; stay open |
| Reply view and preview | `Shift+Enter` | Insert into the original agent draft; do not submit |
| Reply view and preview | `Ctrl+Enter` | Send immediately to the original agent |
| Reply view | `q` | Close; warn before discarding unfinished notes |

### Change the keys

Set `keys` in the plugin options, by view. This example comments with `c`, sends with Enter, and also
cancels a comment with Esc:

```lua
require("rex-annotation").setup({
  keys = {
    reply = { comment = "c", general = "C", send = { "<CR>", "<C-CR>" } },
    editor = { cancel = { "q", "<Esc>" } },
  },
})
```

A value is one key in Neovim notation, a list of keys, or `false` for no key. Actions you leave out keep
their default. Two actions in one view cannot share a key. A mistake stops the setup with an error that
names it. The help on screen shows your keys.

| View | Actions and their defaults |
| --- | --- |
| `replies`: the reply picker | `open` `<CR>`, `manage` `m`, `preview` `p`, `send` `<C-CR>`, `scroll_down` `<C-d>`, `scroll_up` `<C-u>`, `close` `q` `<Esc>` |
| `reply`: one reply | `comment` `<CR>`, `general` `c`, `yes` `<C-y>`, `no` `<C-n>`, `next_heading` `]]` `]h`, `previous_heading` `[[` `[h`, `next_note` `n`, `previous_note` `N`, `search_next` `\n`, `search_previous` `\N`, `edit` `<C-e>`, `remove` `x`, `manage` `m`, `preview` `p`, `copy` `y`, `insert` `<S-CR>`, `send` `<C-CR>`, `wrap` `<C-w>`, `list` `<Esc>`, `close` `q` |
| `editor`: the comment editor | `save` `<CR>`, `newline` `<S-CR>`, `yes` `<C-y>`, `no` `<C-n>`, `quote_up` `<PageUp>`, `quote_down` `<PageDown>`, `cancel` `q` |
| `preview`: the feedback preview | `send` `<C-CR>`, `insert` `<S-CR>`, `copy` `y`, `back` `q` `<Esc>` |
| `notes`: the note list | `edit` `<CR>`, `remove` `x`, `back` `q` `<Esc>` |
| `bookmarks`: bookmarks and messages | `select` `<Space>`, `open` `<CR>`, `send` `<C-CR>`, `add` `a`, `edit` `e`, `remove` `x`, `move_up` `<C-u>`, `move_down` `<C-d>`, `show_bookmarks` `1`, `show_messages` `2`, `close` `q`, `clear` `<Esc>` (clears the selection, then closes) |
| `bookmark`: one bookmark | `send` `<C-CR>`, `copy` `y`, `edit` `e`, `back` `q` `<Esc>` |
| `bookmark_editor` | `save` `<CR>`, `newline` `<S-CR>`, `cancel` `q` |
| `dialog`: questions | `remove` `x` (confirms a removal), `keep` `k`, `discard` `d`, `cancel` `c`, `insert` `i` |

- In the two editors, a plain character works only in Normal mode, so you can still type it. `cancel` always needs Normal mode.
- `remove` takes single keys only, such as `x` or `<CR>`, not `dd`. `keep`, `discard`, `cancel`, and `insert` take exactly one letter or digit. Enter and Esc also answer those questions: they keep your text.
- Everything else is Vim itself, such as `j` / `k`, `v` / `V`, and `/`.

## Insert versus Send

**Shift+Enter inserts without submitting. Ctrl+Enter sends immediately.**
There is no typed `SEND` confirmation.

- **Pi:** Send uses Pi’s follow-up queue while Pi is working and sends right
  away when idle. Insert uses Pi’s editor API, including with Pi-vim, and
  preserves the existing draft. Insert still requires an idle editor.
- **Codex, Claude, and CUX:** insertion uses guarded bracketed paste. Keep the
  original agent at an editable prompt, not a dialog. `Shift+Enter` asks you to
  confirm that prompt is ready before it pastes.
- **Both actions:** the annotation pane closes only after successful delivery.
  Errors keep your notes open. Do not automatically retry a failed operation.

Multiple notes form one compact Markdown payload. Each block quote is followed
by its `Feedback:`. Preview, copy, insert, and Send use the same formatter. Sending feedback may start an agent's
next model response; opening, selecting, and commenting do not send one.

## When delivery fails

1. Keep the annotation pane open so you do not lose the notes.
2. Inspect the original draft. A timeout can mean the paste or Send already
   happened; retrying blindly could duplicate it.
3. Read the error and [troubleshooting guide](setup.md#common-fixes). A changed
   process or conversation must not receive feedback intended for the old one.

The plugin does not select a different session or retry a side effect for you.

## Other terminal panes

In a regular shell pane, use the same shortcut to annotate a read-only snapshot
of the terminal text. Select and comment as usual, then press `y` to copy the
notes. This path is **copy only**: there is no bound agent to receive the text.
A snapshot may include any captured terminal text, not just assistant replies.
Older discarded scrollback cannot be recovered.

## Requirements

The Mac running the source pane needs Rex and its CLI, Neovim with `vim.system`
and `getregion`, and Python 3.9+. Pi also needs its normal Node.js runtime and
registered bridge. You can open Annotate from Rex on that Mac or from Rex on
an iPhone or iPad connected to that Mac through Tailscale. Clipboard copy (`y`)
is unavailable when opening from iPhone or iPad; Preview, Insert, and Send
remain available for supported agents. A plain terminal snapshot cannot send.
See [required tools](setup.md#required-tools) for installation details.

## Privacy and limits

- Annotation drafts, preview, and Neovim search history stay in memory. No swap,
  undo, shada, modelines, user Neovim config, or user plugins are loaded.
- Copy deliberately moves the payload to your clipboard. Insert/Send moves it
  to your agent, which may persist it under that agent's own history settings.
- Agent reply readers export assistant-visible text. They exclude hidden
  reasoning, system instructions, tools, images, and extension state. They
  also read the messages you typed: the reply list gets only your last
  message's ID, time, and position. Full message text is read only while you
  use tab `2` in bookmarks, and stays in that panel unless you save it.
- The reply list shows the **latest 25 replies**, up to 8 MiB, and bookmarks tab
  `2` the **latest 25 messages** you typed, up to 4 MiB. For Claude Code,
  Codex, and Antigravity it reads the latest 4 MiB of the conversation, and up to
  256 MiB when that holds fewer than 25 of them. For OpenCode it
  reads the newest 5,000 records, and older ones only when these hold fewer than
  25 of your messages. Terminal snapshots cap at 4 MiB.
- Native registrations store private IDs, paths, and process identity, not copied
  replies or feedback. Pi uses a private UID/PID-local Unix socket.
- The **Last opened** marker persists locally under
  `$XDG_STATE_HOME/rex-annotation/last-opened` (default: `~/.local/state`).
  It stores only hashed conversation and reply identifiers, not text or notes.
- Shared bookmark text persists locally under
  `$XDG_DATA_HOME/rex-annotation/bookmarks.json` (default:
  `~/.local/share/rex-annotation/bookmarks.json`), in a `0700` directory and
  `0600` file. The store is capped at 16 MiB. It is not sent to an agent unless
  you send or copy it yourself.
- Delivery rechecks the saved Rex pane, process, and conversation. It never
  targets whichever pane happens to have focus; unknown or changed targets fail.
- Force-closing a pane can discard its temporary notes without a warning.

**Next:** [Troubleshooting](setup.md#common-fixes) ·
[Exact-session details](../integrations/README.md) ·
[Related tools](related-tools.md)
