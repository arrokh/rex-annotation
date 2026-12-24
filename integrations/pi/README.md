# Pi bridge for Rex Annotation

[Project README](../../README.md) · [Documentation](../../docs/README.md) ·
[Agent index](../README.md)

## Normal setup

Install [Pi](https://pi.dev/) first. Plain `rex-annotation install` detects Pi.
To select Pi explicitly:

```sh
rex-annotation install --pi
```

Start Pi normally in a Rex pane, then use **Ctrl+S, then o**.
[Usage](../../docs/usage.md) covers selection, comments, insert, and Send.
The sections below explain package registration and the bridge internals.

## Direct package registration

The [standalone project root](../../README.md) is the preferred Pi package:

```sh
pi install /absolute/path/to/rex-annotation
```

The subdirectory remains independently installable, but install only one of the
two paths to avoid loading the same bridge twice.

Existing Pi processes keep their loaded extension. A deliberate `/reload` or a
new process loads a changed bridge, but **either can clear a session-only auth
selection**. Do not reload on the user's behalf. Neovim-only UI changes need
only a new annotation pane, not a Pi reload.

## Operations

- `replies`: visible assistant text from `ctx.sessionManager.getBranch()`, in
  active-branch order. Neovim renders the list newest first with relative time
  and a message preview. No session-file guessing or viewport scraping.
- `insert`: append the exact annotation payload through `ctx.ui.setEditorText`,
  without submission and regardless of Pi-vim Normal/Insert mode. Existing
  draft text is preserved; the result is checked through `getEditorText`.
- `send`: explicitly send the annotation payload through `pi.sendUserMessage`.
  In the reply view or preview, **Ctrl+Enter sends immediately** and may start
  a model response. **Shift+Enter** only inserts a draft; capture does not send.
- `messages`: the messages you typed on the active branch, for bookmarks tab 2.
  It uses the same caps as the native adapters. `replies` also returns
  `lastMessage`, which the reply list uses for its divider. An older bridge
  lacks both: the divider is hidden and tab 2 asks you to reload Pi.
- `snapshot` and `status`: bounded compatibility/read-only operations.

Inserts and sends require the original Rex pane and PID, the pane's current Rex
session, and the same Pi conversation. Insert requires an idle editor and no queued messages; Send
uses Pi’s follow-up queue when busy without interrupting the current turn.
Errors preserve the
annotation pane and draft. Never retry a timeout without checking the source:
the operation might already have happened.

## Privacy and lifecycle

If Rex supplies only `REX_BLOCK`, the bridge resolves that pane’s session
with `rex whoami --json` on startup. It refuses a result for a different pane.
When a request names another session, because the tab moved, the bridge asks Rex
again and answers only if Rex confirms that this pane is now in that session.

The `/rex-annotation` skill, shared with Codex, only checks this bridge in Pi.

The event-driven socket is `/tmp/rex-annotate-pi-<uid>/<pid>.sock`; its directory
is private (`0700`) and the socket is `0600`. There is no TCP listener, polling,
transcript-copy file, annotation handoff file, or automatic agent message.

The reply list exports text blocks only. It excludes hidden thinking, tool
calls/results, system instructions, extension state, and images. Your own typed
messages are read only for `lastMessage` (ID, time, position) and, when you
press `2` in bookmarks, for the `messages` list. A skill or goal command is
listed as you typed it, not as the prompt Pi built from it. Messages from other
agents and automatic goal continuations are skipped.
Real code/table pipes and multiline text are preserved. The list holds
the latest 25 replies, up to 8 MiB encoded; one reply can be up to 4 MiB. Requests and responses are
bounded in size/time; Neovim waits at most three seconds for the socket.

The bridge closes on normal Pi shutdown/reload. Force-kill can leave a stale
socket inode, but no transcript payload file. Do not remove a live process's
socket. Old/missing bridges produce an actionable error rather than falling
back to an unrelated session.

## Tests

From the project root:

```sh
node --test integrations/pi/test/*.test.mjs
```

See the [development guide](../../docs/development.md#optional-live-checks) for
disposable, network-denied actual Pi/Pi-vim checks. No production agent message
is sent by those tests.

**Next:** [Setup/status](../../docs/setup.md#status-and-doctor) ·
[Privacy and limits](../../docs/usage.md#privacy-and-limits)
