#!/usr/bin/env python3
"""Find the Claude Code background session that a Rex pane shows.

Claude Code runs a background session in its daemon, outside any pane. A pane shows
one through a client process: `claude attach <id>`, or an interactive session moved
into agent view. Claude's hooks run in the daemon's process, so they never bind that
pane. The pane title, set by the pane's own Claude process, is the name of the session
it shows, and `claude agents --json` lists the running sessions by name.
"""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import uuid
from typing import Any, Callable, Dict, List, Optional, Tuple

import native_scope
from session_replies import ReplyError, ReplyTimeout

AGENTS_TIMEOUT_SECONDS = 5  # A busy Mac can take over 3 s to start a Claude binary it has not run lately.
MAX_AGENTS_OUTPUT = 1024 * 1024


def _pane_title(rex_session: str, rex_block: str) -> Optional[Dict[str, Any]]:
    """Return Rex's terminal title for the pane and the PID that set it."""
    try:
        return native_scope._run_rex_query(["block", "call", "-s", rex_session, "-b", rex_block, "title"])
    except ReplyTimeout:
        raise
    except ReplyError:
        return None


def _running_sessions(executable: str) -> Optional[List[Dict[str, Any]]]:
    """Return `claude agents --json`: the running interactive and background sessions."""
    if not os.access(executable, os.X_OK):
        # An update can remove the pane's binary while it runs; any installed claude lists the same sessions.
        executable = shutil.which("claude")
        if not executable:
            return None
    try:
        result = subprocess.run([executable, "agents", "--json"], stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=AGENTS_TIMEOUT_SECONDS, check=False)
    except subprocess.TimeoutExpired:
        raise ReplyTimeout("claude agents timed out")
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0 or len(result.stdout) > MAX_AGENTS_OUTPUT:
        return None
    try:
        sessions = json.loads(result.stdout.decode("utf-8"))
    except (UnicodeError, ValueError):
        return None
    if not isinstance(sessions, list):
        return None
    return [session for session in sessions if isinstance(session, dict)]


def shown_session(pid: int, executable: str, rex_session: str, rex_block: str,
                  claude_pid: int, pane_title: Optional[Callable[[], Any]] = None,
                  running_sessions: Optional[Callable[[], Any]] = None) -> Optional[Dict[str, Any]]:
    """Return the background session this Claude pane shows instead of its own, else None.

    `pid` is the pane's foreground process. `claude_pid` differs only under CUX, which runs
    Claude as its child. `pane_title` and `running_sessions` return the results of requests
    already under way.
    """
    pane = pane_title() if pane_title else _pane_title(rex_session, rex_block)
    title = pane.get("title") if isinstance(pane, dict) else None
    owner = pane.get("owner") if isinstance(pane, dict) else None
    if not isinstance(title, str) or not title or not isinstance(owner, dict) or owner.get("pid") != pid:
        return None  # Only the pane's own Claude or CUX process may name the session it shows.
    sessions = running_sessions() if running_sessions else _running_sessions(executable)
    if sessions is None:
        return None
    if any(session.get("pid") == claude_pid and session.get("name") == title for session in sessions):
        return None  # It shows its own session, which its hooks bind.
    shown = [session for session in sessions
             if session.get("kind") == "background" and session.get("name") == title and session.get("pid") != claude_pid]
    if len(shown) > 1:
        raise ReplyError("several Claude background sessions are named {!r}; rename one with /rename".format(title))
    return shown[0] if shown else None


def transcript_path(session_id: Any, cwd: Any) -> Tuple[str, bool]:
    """Return the session's transcript and whether Claude has yet to write it."""
    try:
        valid = isinstance(session_id, str) and str(uuid.UUID(session_id)) == session_id
    except ValueError:
        valid = False
    if not valid:
        raise ReplyError("Claude background session id is malformed")
    configured = os.environ.get("CLAUDE_CONFIG_DIR")
    projects = (Path(configured).expanduser() if configured else Path.home() / ".claude") / "projects"
    found = [path for path in projects.glob("*/" + session_id + ".jsonl") if not path.is_symlink()]
    if len(found) > 1:
        raise ReplyError("several Claude transcripts belong to background session {}; refusing to guess".format(session_id))
    if found:
        return str(found[0]), False
    # Claude writes the transcript with the first message, in a folder named after the cwd.
    folder = re.sub(r"[^A-Za-z0-9]", "-", cwd) if isinstance(cwd, str) and cwd else "unknown"
    return str(projects / folder / (session_id + ".jsonl")), True
