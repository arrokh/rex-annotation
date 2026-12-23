# Claude Code and CUX

[Project README](../../README.md) · [Documentation](../../docs/README.md) ·
[Agent index](../README.md)

## Normal setup

Install [Claude Code](https://code.claude.com/docs/en/quickstart), or use your
existing CUX setup. Plain `rex-annotation install` detects Claude and CUX.
To select this integration explicitly:

```sh
rex-annotation install --claude
```

Then start **`claude` or `cux` normally inside Rex**. No annotation launcher or
manual plugin load is required. Press **Ctrl+S, then o** to choose a reply.
[Usage](../../docs/usage.md) explains selection, comments, insert, and Send.

## Hooks and configuration

Setup merges owned lifecycle hooks into
`$CLAUDE_CONFIG_DIR/settings.json` (normally `~/.claude/settings.json`). Use the
same override for setup and the agent. Other hooks, permissions, authentication,
and explicit hook-disable/managed policies are preserved.

SessionStart/UserPromptSubmit bind the exact native session and transcript;
Stop refreshes metadata and SessionEnd removes only the matching registration.
Subagent events cannot replace a foreground binding. Existing processes are not
restarted or reloaded by installation.

## Background sessions

A Claude Code background session runs in Claude's daemon, outside the pane.
A pane shows one through `claude attach <id>`, `claude agents`, or after you
move a session into agent view with **←**. CUX panes work the same way. Hooks
for that session run in the daemon, so they never bind the pane. For each
Annotate, the adapter instead finds the session the pane shows:

1. Rex reports the pane title. The title must have been set by the pane's own
   Claude process, or by CUX when CUX runs it.
2. `claude agents --json` lists the running sessions. When the title is the name
   of the pane's own session, its hook binding is used as before.
3. Otherwise, the one background session with that name is used, with its
   transcript `<sessionId>.jsonl` under `$CLAUDE_CONFIG_DIR/projects`.

Nothing is written for these sessions; each read and Send checks them again.
If two background sessions have the same name, Annotate refuses to guess:
rename one with `/rename`. A background session with no messages yet shows an
empty reply list. If Rex or Claude does not answer in time, Annotate says so
instead of showing the pane's own, possibly old, session.

## CUX uses the same adapter

CUX is a Claude launcher, not a fourth integration. Its foreground PTY wrapper
owns delivery; the native Claude child's PID/start identity owns transcript
validity. An exited child invalidates the old binding. A resumed child registers
again, and a delayed old SessionEnd cannot delete that new child's registration.

Account enrollment, credentials, refresh, and switching remain entirely under
CUX control. Rex Annotation does not run CUX account commands.

## Optional plugin launcher

This directory contains adapter code, **not a standalone Claude plugin**. The
repository root supplies `.claude-plugin/plugin.json`, `hooks/hooks.json`, and
the shared transcript reader.

The optional `./bin/rex-annotation claude` source launcher loads that root plugin
and preserves the native PID with `exec`. Normal installed user hooks are the
default workflow; do not load this subdirectory alone as a plugin.

**Next:** [Native transcript safety and limits](../README.md#privacy-limits-and-format-caveats) ·
[Troubleshooting](../../docs/setup.md#common-fixes) ·
[Uninstall owned hooks](../../docs/setup.md#uninstall)
