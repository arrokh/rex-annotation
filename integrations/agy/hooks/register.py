#!/usr/bin/env python3
"""Antigravity (agy) lifecycle hook adapter for exact session transcript registration."""

import json
import os
import sys
from pathlib import Path

INTEGRATIONS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(INTEGRATIONS))
sys.dont_write_bytecode = True

from session_replies import ReplyError, invalidate_binding, register_binding  # noqa: E402
from native_scope import resolve_scope  # noqa: E402


def _hook_input():
    raw = sys.stdin.buffer.read(65537)
    if len(raw) > 65536:
        raise ReplyError("Antigravity hook input is oversized")
    try:
        payload = json.loads(raw.decode("utf-8"))
    except (UnicodeError, json.JSONDecodeError) as error:
        raise ReplyError("Antigravity hook input is malformed: {}".format(error))
    if not isinstance(payload, dict):
        raise ReplyError("Antigravity hook input must be a JSON object")
    return payload


def _preferred_transcript(transcript_path: str) -> str:
    path = Path(transcript_path).expanduser()
    if path.name == "transcript.jsonl":
        full = path.with_name("transcript_full.jsonl")
        if full.is_file() or not path.exists():
            return str(full)
    return str(path)


def main():
    try:
        if not os.environ.get("REX_BLOCK"):
            return 0
        payload = _hook_input()
        scope = resolve_scope("agy")
        if scope is None:
            return 0
        rex_session, rex_block, pid = scope[:3]
        event = payload.get("hookEventName")
        conversation = payload.get("conversationId")
        transcript = payload.get("transcriptPath")
        if event in ("SessionStart", "PreInvocation", "Stop") and isinstance(conversation, str) and conversation:
            if event == "SessionStart":
                invalidate_binding("agy", pid, rex_session, rex_block)
            if isinstance(transcript, str) and transcript:
                register_binding(
                    "agy",
                    pid,
                    rex_session,
                    rex_block,
                    conversation,
                    _preferred_transcript(transcript),
                    allow_pending=True,
                )
    except ReplyError as error:
        print("rex-annotation Antigravity hook: {}".format(error), file=sys.stderr)
    finally:
        # Antigravity hooks must output a JSON object on stdout.
        print("{}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
