---
name: rex-annotation
description: Connect the current agent session to Rex Annotation. In Codex CLI, registers the exact active thread when Annotate reports no bound session. In Pi, checks the annotation bridge.
---

# Connect this session to Rex Annotation

Run the installed helper from this session's shell tool, in any agent:

```bash
python3 "$HOME/.agents/skills/rex-annotation/scripts/register_current.py"
```

The helper finds the agent in this Rex pane. Report its message or exact error,
then stop. Keep transcript text out of the report. If Rex context is missing, ask
the user to start the agent inside Rex; leave the current process untouched.

## Pi

Pi needs no registration: its extension runs a bridge. The helper only checks
that bridge. If it asks for `/reload`, tell the user; do not reload for them,
because a reload can clear session-only auth.

## Codex CLI

Native lifecycle hooks normally register sessions automatically. If Codex is
waiting for hook approval, ask the user to review `/hooks` and stop; approval
remains theirs.

The helper uses Codex's `CODEX_THREAD_ID` and matches only rollout filenames for that exact thread. It writes metadata only; it does not copy the transcript. If more than one rollout matches, report the error and ask the user to enable the Rex Codex SessionStart hook so Codex supplies its exact active transcript path. Never choose the newest rollout by timestamp or guess a session id.

The helper verifies the exact Rex foreground process and conversation; it also
supports ordinary `codex` launches without a wrapper.

## Other agents

Claude Code and Antigravity register through their own hooks, and OpenCode needs
no registration. The helper says so and changes nothing.
