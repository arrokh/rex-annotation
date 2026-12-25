# Shared bookmarks design

[Documentation](README.md)

**Status:** Implemented

## Goal

Press **Command+Shift+B** or **Ctrl+S, then `b`** in any supported coding-agent pane to open a shared
bookmarks panel. Reuse the Neovim overlay and familiar list interactions from
**Ctrl+S, then `o`**, but do not bind the bookmarks to the active agent or
conversation. Pi, Codex CLI, Claude Code/CUX, and other supported agents on the
same Rex host see the same list.

## MVP interaction

- Show bookmarks in a keyboard-first list; use `j`/`k` to move, `/` to search,
  **Enter** to view, and `q`/Esc to return or close.
- Press `a` to create, `e` to edit, and `x` then `x` to confirm deletion. Show
  an `a` create hint in the empty state.
- `Space` selects bookmarks. **Ctrl+Enter** then sends them as one message, in
  list order with a blank line between them, and `x` then `x` removes them. One
  store request removes them all, or none if any changed in another panel.
- Keep the existing overlay placement, focus restoration, and Mac/iOS behavior.
  The panel is usable without reading the current agent transcript.
- Tab `2` lists the latest 25 messages you typed in the current pane's
  conversation. It reads them through the agent adapters only when you press `2`,
  or when the panel gets focus again on that tab.
  Saving a message creates an ordinary bookmark snapshot; the store stays
  independent of agents and transcripts.
- Viewing a bookmark can offer `y` to copy its text.
- **Ctrl+Enter** sends a bookmark to the agent in the pane the panel was opened
  from, never to the focused pane. The panel finds that pane's process and
  conversation when you press it, and uses the same delivery checks as Annotate.

## Bookmark and storage

For the MVP, a bookmark is a reusable text snippet with a required title and
body, plus a stable ID, created/updated timestamps, and a revision counter used
to reject stale edits or deletions. This is a portable snapshot, not a live link
to an agent reply. Sort by most recently updated, until the user moves a bookmark with
`Ctrl+U`/`Ctrl+D`. The file then also holds `order`, a list of IDs next to the records:
those keep their place, and other bookmarks come first. Older versions ignore it, and
drop it when they save.

Keep one user-level store at
`${XDG_DATA_HOME:-~/.local/share}/rex-annotation/bookmarks.json`, shared by all
agent integrations on that Rex host. Use a dedicated store module for list,
create, update, and delete; it owns validation, serialization, and persistence.
Use a private directory/file (`0700`/`0600`), atomic replacement, and a write
lock plus version checks so two open panels cannot silently overwrite or delete
each other's changes. Invalid or unreadable data must fail visibly without
replacing the original file. The store is capped at 16 MiB. Do not use agent auth, transcripts, or the transient
`XDG_STATE_HOME` reply-binding store. No network sync is in scope.

## Implementation seam and checks

Bind the Rex bookmarks action to `ctrl+s>b` and `cmd+shift+b`, and back it with the shared
store. Keep storage independent of agent-specific reply readers; let the view
own navigation and editing while the store owns durable records. Verify create,
read, update, and delete across a process restart; confirm one agent's changes
appear when opened from another; cover empty, corrupt, and concurrent-write
cases; and check that existing `ctrl+s>o` behavior remains unchanged.

## Chosen MVP interpretation

Bookmarks are titled reusable text snippets, not pins to agent replies. Pinning
replies would need a saved reply snapshot and source metadata, plus a policy for
conversations that are removed or no longer available.
