#!/usr/bin/env python3
"""Register the exact Codex thread, or say how the agent in this pane connects instead."""

import json
import os
import socket
import sys
from pathlib import Path

INTEGRATIONS = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(INTEGRATIONS))
sys.dont_write_bytecode = True

import native_scope  # noqa: E402
import session_replies  # noqa: E402
from native_scope import rex_scope  # noqa: E402


HOOK_AGENTS = {"claude": "Claude Code", "agy": "Antigravity"}


def _pane():
    """Return this pane's Rex session, block and foreground process, or None."""
    block = os.environ.get("REX_BLOCK")
    if not block:
        return None
    environ = {key: value for key, value in os.environ.items() if key != "REX_SESSION"}
    try:
        location = native_scope._run_rex_query(["whoami", "--json"], environ)
        if location.get("block_id") != block or not isinstance(location.get("session_id"), str):
            return None
        return location["session_id"], block, native_scope._run_rex_process(location["session_id"], block)
    except session_replies.ReplyError:
        return None


def _is_pi(process):
    # The same rule as M.identity in rex/annotate_core.lua.
    foreground = process.get("foreground")
    if not isinstance(foreground, dict) or process.get("last_exit"):
        return False
    script = foreground.get("script") or ""
    return os.path.basename(foreground.get("path") or "").startswith("node") and (
        foreground.get("argv0") == "pi" or ("/pi-coding-agent/dist/" in script and script.endswith("cli.js")))


def _pi_status(session, block, pid):
    """Ask the running Pi's own bridge whether Annotate can use it. Returns an error or None."""
    request = {"version": 1, "pid": pid, "session": session, "block": block, "op": "status"}
    try:
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(3)
            client.connect("/tmp/rex-annotate-pi-{}/{}.sock".format(os.getuid(), pid))
            client.sendall(json.dumps(request).encode() + b"\n")
            data = b""
            while len(data) <= 65536:
                chunk = client.recv(8192)
                if not chunk:
                    break
                data += chunk
        response = json.loads(data.decode("utf-8"))
    except (OSError, ValueError) as error:
        return str(error) or "no answer"
    if isinstance(response, dict) and response.get("ok") is True:
        return None
    return str(response.get("error") if isinstance(response, dict) else "invalid answer")


def _other_agent():
    """Handle a pane that runs another agent. Returns an exit code, or None for Codex or unknown."""
    pane = _pane()
    if pane is None:
        return None
    session, block, process = pane
    if _is_pi(process):
        failure = _pi_status(session, block, native_scope._foreground_pid(process))
        if failure is None:
            print("This is Pi. Its Rex Annotation bridge is connected, so no registration is needed. "
                  "Use the Annotate shortcut (default: Ctrl+S, then o).")
            return 0
        print("This is Pi, and its Rex Annotation bridge does not answer for this pane: {}. "
              "Run /reload in Pi when it is idle; that can clear session-only auth. If it still fails, run "
              "`rex-annotation status --pi`.".format(failure), file=sys.stderr)
        return 1
    agent = native_scope._recognized_agent(process)
    if agent in HOOK_AGENTS:
        print("This is {}. Its hooks register the session when you send a prompt; this Codex helper is not used. "
              "If Annotate still finds no session, run `rex-annotation status`.".format(HOOK_AGENTS[agent]), file=sys.stderr)
        return 1
    if agent == "opencode":
        print("This is OpenCode. Annotate finds its session directly, so no registration is needed.")
        return 0
    return None


def main():
    try:
        thread_id = os.environ.get("CODEX_THREAD_ID")
        if not thread_id:
            handled = _other_agent()
            if handled is not None:
                return handled
            raise session_replies.ReplyError(
                "Codex did not expose CODEX_THREAD_ID; invoke this skill from a Codex CLI tool shell"
            )
        thread_id = session_replies._require_token(thread_id, "CODEX_THREAD_ID", 128)
        try:
            import uuid

            thread_id = str(uuid.UUID(thread_id))
        except ValueError:
            raise session_replies.ReplyError("CODEX_THREAD_ID must be a Codex UUID")
        scope = rex_scope("codex")
        if scope is None:
            handled = _other_agent()  # Another agent can inherit CODEX_THREAD_ID.
            if handled is not None:
                return handled
            raise session_replies.ReplyError("Run this skill in the foreground Codex session inside Rex")
        rex_session, rex_block, pid = scope

        transcript = None
        # Reuse the native SessionStart path only when it is the same exact thread
        # and Rex binding. This also avoids choosing among historical rollouts.
        try:
            _, existing = session_replies._current_binding(pid, "codex", rex_session, rex_block)
            if existing.get("conversation_id") == thread_id:
                session_replies._parse_transcript("codex", existing["transcript_path"], thread_id, scope="check")
                transcript = existing["transcript_path"]
        except session_replies.ReplyError:
            pass
        if transcript is None:
            transcript = session_replies.find_codex_transcript(thread_id)
        record = session_replies.register_binding(
            "codex", pid, rex_session, rex_block, thread_id, transcript
        )
        print("Registered Codex thread {} for Rex reply selection.".format(record["conversation_id"]))
        return 0
    except session_replies.ReplyError as error:
        print("rex-annotation Codex skill: {}".format(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
