# Changelog

[Project README](README.md) · [Documentation](docs/README.md)

## 0.2.37

- Change any key inside the views with the new `keys` option in `setup()`. The help lines show your keys. See [Change the keys](docs/usage.md#change-the-keys).
- `theme = "terminal"` makes the views use the colors of your Rex theme, dark or light. The bundled theme stays the default.
- General comments (`c`) show above the reply after you save them. With more than three, the newest three show, and `m` lists all of them.
- The new `init` option runs your own Lua file in the views, for your own keys or a plugin such as flash.nvim. It runs after the view is drawn, so it does not delay the reply. It works in local sessions only.
- Run `rex-annotation install` after the upgrade, so that Rex loads the new options.

Thanks to @chikko80 for all four.

## 0.2.36

- New shortcuts work after an upgrade. The Rex app keeps its saved shortcuts until `init.lua` changes, so **Command+Shift+B** did nothing for some people who upgraded to 0.2.35. `rex-annotation install` now writes the plugin version in a comment in `init.lua`, and the app then loads the new shortcuts. Run it after each upgrade.

## 0.2.35

- `Command+Shift+B` opens the bookmarks directly, like `Command+Shift+O` for annotations. `Ctrl+S`, then `b` still works.
- The Annotate panel shows its full header, with the keys and column names, from the start. **Reading the replies…** stands in the middle, and nothing above it moves when the replies arrive. Your messages and a slow bookmark list open the same way.
- After **Ctrl+Enter**, in Annotate and in bookmarks, the floating panel minimizes at once and closes 500 ms later. If the message cannot be sent, the panel stays open as before.
- `Ctrl+U` and `Ctrl+D` move a bookmark, or all selected ones, up or down the list. Every panel keeps that order. A bookmark you edit stays in its place, and new ones go on top. Until you move one, the latest edit still comes first.

## 0.2.34

- Select several bookmarks with `Space` (or `V` and `Space` for a range). `Ctrl+Enter` sends them as one message, and `x` then `x` removes them together. Esc clears the selection.
- Submitting with `Ctrl+Enter` is much faster: in tests about 12–40 ms instead of 55–670 ms for Codex, Antigravity, OpenCode, and Pi, and 125–190 ms instead of about 500 ms for Claude Code, which waits for `claude agents`. The processes a delivery needs now start when the view opens and end with it. The pane and the conversation are still checked right before the paste, and with Rex 1.0.1 again before Enter.
- Pi: inserting text with a tab no longer reports an error after the text is already in the editor. Reload Pi when it is safe to get this.
- The reply list and your messages open about twice as fast for Claude Code, Codex, Antigravity, and OpenCode. Codex and Antigravity no longer wait for `lsof` on macOS. Reload Rex once to get all of it.
- Moving between the reply list and a reply is faster: the panel draws your replies while you read and only switches to them on a key.
- The Annotate panel shows its title at once, with **Reading the replies…**, instead of staying empty until they are read. The first read is also faster for Codex and OpenCode.
- The bookmark list opens without waiting for a Python process.

## 0.2.33

- The reply list and both bookmark tabs are tables with named columns: `Time`, `Notes`, `Reply`; `Edited`, `Title`, `Text`; and `Time`, `Message`. Text that does not fit ends with `…` and adjusts when you resize the pane. The tabs are now called `Bookmark` and `Messages`.
- Keyboard hints share one format, with the key highlighted. They wrap in a narrow pane instead of being cut, and the title bar no longer repeats them.

## 0.2.32

- Annotate keeps working after you move an agent's tab to another Rex session. Before, Pi failed with "Pi process/pane binding changed", and the other agents could fail until their next reply. Restart or reload a running Pi to use this.
- The `rex-annotation` skill knows which agent runs it. In Pi it checks the annotation bridge instead of failing on a missing `CODEX_THREAD_ID`.

## 0.2.31

- Bookmarks tab `2` lists only the latest 25 messages you typed, like the reply list, so it opens fast in a long conversation. Saved bookmarks are still all listed. Restart or reload a running Pi to use this.

## 0.2.30

- `rex-annotation install` keeps your own Rex loader when it is a regular file that already loads this install. 0.2.29 accepted it only as a symlink, and otherwise stopped before setting up any agent.

## 0.2.29

- `rex-annotation status` and `install` accept a loader that uses `loadfile(...)("module")` with `require("rex-annotation").setup({...})` in `init.lua`. Before, `status` reported a missing loader, and `install` refused a linked one. Both now also notice when nothing calls `setup` for such a loader.

## 0.2.28

- Press `Ctrl+Enter` on a bookmark, in the list or its detail view, to send it to the agent in the pane you opened the panel from.
- Bookmarks no longer show old data: tab `2` reads your messages each time you show it, both lists refresh when an open panel gets focus again, and the header changes as soon as reading starts.

## 0.2.27

- Pi: messages from other agents and automatic goal continuations no longer count as yours, so "Your last message" and the bookmarks list are correct. Skill and goal commands are listed as you typed them, not with their full prompt. Restart or reload a running Pi to use this.

## 0.2.26

- The reply list shows only the latest 25 replies again, so it opens fast for a conversation of any length. It reads further back only when the recent part holds fewer than 25. This replaces the full reply history of 0.2.25 and its 3-second limit.
- Bookmarks tab `2` lists every message you typed in the conversation, up to 20,000. It shows a notice while it reads, and says when older messages could not be listed.
- Pi follows the same limits. Restart or reload a running Pi to use them.

## 0.2.25

- List the full history of a long Claude Code, Codex, or Antigravity conversation, up to its newest 20,000 replies or 8 MiB of replies. Reading it needs much less memory than before. If the full history cannot be read safely, or takes over 3 seconds to read, Annotate uses the latest 32 MiB as before.
- Pi: show the newest replies of a very long conversation instead of an error. Restart or reload a running Pi to use this.

## 0.2.24

- List more of a long Claude Code, Codex, or Antigravity conversation: the latest 32 MiB instead of 4 MiB. If that much history cannot be read safely, Annotate uses the latest 4 MiB as before.
- When Rex or Claude is too slow to say which session a pane shows, say so instead of opening the pane's old session. Allow more time first.
- Show a short message instead of a Python traceback when an agent session cannot be read.

## 0.2.23

- Open Claude Code conversations where Claude read an image in the middle of a response. 0.2.22 fixed this only for skills.

## 0.2.22

- Read the background session a CUX pane shows, including in `cux agents`, instead of reporting "No visible assistant replies" from the pane's old session.
- Open Claude Code conversations where a skill loaded in the middle of a response, instead of refusing them with "ambiguous active branch".

## 0.2.21

- Support OpenCode (`opencode`): read its replies and your typed messages from its local database, then insert or send feedback to the session the pane's title names. If the title names no session, or more than one session matches it, Annotate refuses instead of guessing.
- On Rex 1.0.2 and later, Send pastes and presses Enter in one step, so no other input can land between them. Older Rex servers keep the separate paste and Enter. Send still requires bracketed paste.

## 0.2.20

- On iPad, open **Annotate** and **Bookmark** for the pane the iPad shows, not the pane Rex last focused, and return there on close. If the app moves focus back to the old pane twice right after opening, take it back twice.
- Read replies in Claude Code panes that show a background session (`claude attach`, agent view), and in forked conversations that copied a compacted history.

## 0.2.19

- Mark your last message in the reply list, and list the messages you typed in bookmarks tab `2`, so you can edit one and save it as a bookmark. Works with Claude Code/CUX, Codex, Antigravity, and Pi; reload Pi to get its new bridge.
- Add opt-in `ios_placement = "overlay"` to open iPad views as a floating pane, as on the Mac, and opt-in `debug = true` to log which pane each open targeted. A second open now brings back the open view, keeping unsent notes.
- List the palette actions as **Annotate** and **Bookmark** under **rex-annotation**.

## 0.2.18

- Add Amber setup, Antigravity replies, remote bookmark copying, and richer reply navigation.
- Keep long links and table cells readable in reply detail. Scope summaries to their conversation and Claude prompts to the active branch.

## 0.2.17

- Move the shared bookmarks shortcut to `Ctrl+S`, then `b`.

## 0.2.16

- Add shared local bookmarks across coding-agent panes. Open them with `Ctrl+S`, then `p`; create, search, copy, edit, or remove reusable text snippets.

## 0.2.15

- Start the Pi annotation bridge when Rex supplies `REX_BLOCK` but omits `REX_SESSION`. Resolve the exact pane before opening the bridge.

## 0.2.14

- Restore Claude Code, CUX, and Codex reply binding when Rex only provides `REX_BLOCK`. Hooks resolve the exact block’s session before validating the foreground process.

## 0.2.13

- Ask the Rex iPhone/iPad client to select the new Annotations tab after opening it. If the client cannot switch, the tab is still available manually.
- Send annotations to busy Pi sessions as a follow-up, without interrupting the active turn. Inserting into a draft still requires an idle editor.

## 0.2.12

- Open annotations in a dedicated tab on iPhone and iPad to avoid relying on floating-pane input focus. Mac still uses a floating pane.
- Add a physical O key binding alongside the existing `Command+Shift+O` binding. Physical iPad keyboard behavior has not yet been verified.

## 0.2.11

- Add `Command+Shift+O` as a direct shortcut to open annotations, including with a hardware keyboard on iPad. Keep `Ctrl+S`, then `o` available.

## 0.2.10

- Open the annotation pane at full Rex window width on iPhone and iPad. The Mac default remains half width.

## 0.2.9

- Allow Rex on iPhone and iPad to open annotations over Tailscale when the source pane runs on the same Mac as the Rex server. Clipboard copy is unavailable for these clients.

## 0.2.8

- Send the combined annotation draft directly from the reply picker with `Ctrl+Enter`.
- Open the annotation pane at 50% of the Rex window width, regardless of how narrow the source pane is.

## 0.2.7

- Manage notes across all replies with `m`, from the picker or any reply. `p` previews the combined feedback.
- Open the annotation pane at half the source pane’s width by default; the interface reflows when resized.

## 0.2.6

- Open a keyboard-navigable note list with `m`. Edit a selected note with Enter, or remove it with `x` and confirmation. Saving returns to the note list without closing the pane.

## 0.2.5

- Show **Last opened** on its own divider above the previously newest reply.
- Preview the combined draft with `p` and manage notes on the highlighted reply with `m` directly from the reply picker.
- Press `x` in reply detail to remove the newest note on the current line. Confirm with `x`, or cancel with `q` or `Esc`.

## 0.2.4

- Mark the previously newest reply as **Last opened** for each conversation. The marker stays fixed while navigating the open pane.
- Keep annotations across replies in one draft, and show note counts beside annotated replies in the picker.
- Press `Ctrl+Y` or `Ctrl+N` in reply detail to annotate the current line with `Yes` or `No` without opening the comment editor or sending feedback.

## 0.2.3

- Open long Claude sessions when the retained transcript starts with a tool result whose call was outside the read window.

## 0.2.2

- Render simple bold, inline code, and links in terminal reply detail, and align simple Markdown tables. Preserve the original Markdown when quoting or annotating.

## 0.2.1

- Style Markdown headings, list markers, quotations, and fenced code directly in terminal reply detail without changing the quoted text.

- Remove the experimental web preview, its localhost certificate setup, and the `Ctrl+S`, then `Shift+O` binding. The terminal annotator remains available.
- Save comments with `Enter` and add comment newlines with `Shift+Enter`. In reply detail and preview, use `Shift+Enter` to insert and `Ctrl+Enter` to send.

## 0.2.0

- Bundle an optional, sample-only Markdown review prototype for Rex Quick Look. Run `rex-annotation web-preview --trust-local-certificate` and Shift+Cmd-click the printed HTTPS link.
- Bind `Ctrl+S`, then `Shift+O` to Rex Quick Look for on-screen items. Lowercase `o` still opens the terminal annotator.
- Keep annotations open when Pi is busy and show a retry hint without a blocking Neovim prompt.

## 0.1.16

- Use `Ctrl+E` to edit, `Ctrl+W` to toggle wrapping, and `Ctrl+Enter` to save a comment. Use `n` and `N` to jump between notes; remove the bracket aliases.
- Shorten the Markdown payload to quote-and-feedback pairs while keeping multiline content.

## 0.1.15

- Jump between annotations with `n` and `N`. Repeat Vim searches with `\n` and `\N` in reply detail.
- Use muted sage, rose, and slate-blue highlights for Yes, No, and other comments.

## 0.1.14

- Show the exact selected quote in a scrollable, read-only preview when creating or editing a comment.
- Save `Yes` and `No` comments with `Ctrl+Y` and `Ctrl+N` without sending anything to the agent.
- Jump between saved annotations with `[a` and `]a`; use `\e` to edit the focused annotation directly.

## 0.1.13

- Fix Claude and CUX reply discovery when transcript rows carry different `sessionId` and `session_id` values. The canonical `sessionId` still has to match the bound conversation.

## 0.1.12

- Use Claude's persisted `last-prompt.leafUuid` to select a provable active branch, including opaque checkpoints; unresolved forks still fail closed.
- Add regression coverage for active-branch selection and stale-reply exclusion.

## 0.1.11

- Return from an opened reply to the reply list with Esc, restoring selection and picker options while confirming before discarding unfinished annotations.
- Toggle reply line wrapping with `\w` and show the current wrap mode in the statusline.
- Add regression coverage for back navigation, wrap toggling, and unfinished annotations.

## 0.1.10

- Read only the latest bounded window of native transcripts, so large session histories do not block recent reply annotations.
- Preserve Codex session identity and reject truncated Claude history unless its remaining graph still proves one unambiguous conversation.
- Add regression coverage for oversized transcripts, recent-record limits, and ambiguous truncated branches.

## 0.1.9

- Reorganize the README and guides around setup, use, troubleshooting, and development; add a documentation index, per-agent navigation, and references to Herdr Annotate, Plannotator, and Plannotator TUI.
- Check documentation links, heading targets, and routes back to the index with offline tests.

## 0.1.8

- Fix Claude/CUX reply loading after parallel tool calls: distinguish streamed response blocks and matched tool results from genuine conversation forks.
- Validate logical graph continuity through progress, attachments and explicit compaction links; keep genuine forks, malformed identities and cycles fail-closed.
- Validate all tool-result IDs in mixed text/image context records, including parallel tool results, without exporting private context.
- Add regressions based on the actual failing graph shape and cover it in Claude/CUX picker, insert and Send smoke tests.

## 0.1.7

- Recover Codex's deferred startup binding from the single rollout open by the exact Rex foreground PID, so resumed sessions work before a new prompt.
- Reject missing, ambiguous, replaced, or non-foreground rollout files; never choose by recency.
- Add no-input native startup coverage for Codex's deferred lifecycle hooks.

## 0.1.6

- Make plain installation detect and configure Pi, Codex, and Claude/CUX automatically, with no extra setup flags.
- Enable and persist approval for only Rex Annotation's exact Codex hooks through Codex's native config API; verify trust without a manual `/hooks` step.
- Activate and verify running Rex config automatically; leave existing coding-agent processes and authentication untouched.
- Verify selected CLIs and Pi registration, and report hook-policy blockers instead of claiming setup succeeded.

## 0.1.5

- Show complete multiline startup errors safely instead of crashing the annotation error screen.
- Remove obsolete old-tap migration guidance and keep GitHub release titles version-only.

## 0.1.4

- Give saved annotation spans and note labels a dedicated high-contrast yellow highlight, distinct from active text selection.

## 0.1.3

- Treat CUX as Claude for setup, diagnostics, foreground delivery and child-restart-safe transcript binding.
- Keep every detail-view shortcut visible in a compact, width-aware multiline header that reflows on resize without changing reply text.

## 0.1.2

- Automatically bind normal `codex` and `claude` launches inside Rex through native lifecycle hooks; no wrapper or CLI replacement is required.
- Install Claude user hooks idempotently and diagnose their actual registration rather than only plugin packaging.
- Maintain the Homebrew formula in this repository; add explicit custom-tap installation and legacy-tap migration steps.

## 0.1.1

- Use native macOS libproc for process identity; no setuid ps execution in sandboxed hooks.
- Bind new Codex/Claude sessions before their first transcript is persisted, without weakening delivery validation.
- Add a real native startup smoke test and explicit Neovim/Python/Rex prerequisites.

## 0.1.0

Initial public release.

- Neovim reply picker for Pi, Codex CLI, and Claude Code in Rex.
- Compact aligned reply timestamps, Enter comments, and persistent quote highlights.
- Non-submitting `s` and immediate `S`; successful delivery closes the overlay.
- Exact-session integration, bounded transcript reads, and private metadata-only bindings.
- Homebrew packaging, detected-agent setup, and read-only status/doctor.
- MIT license.
