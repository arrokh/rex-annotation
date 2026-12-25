#!/usr/bin/env python3
"""Exact-session reply bindings and native transcript readers for Rex Annotation."""

import argparse
import collections
import datetime as _datetime
import hashlib
import json
import os
import re
import stat
import sys
import threading
import unicodedata
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Set, Tuple

MAX_TRANSCRIPT_BYTES = 4 * 1024 * 1024
MAX_TRANSCRIPT_ENTRIES = 5000
# Product rule (docs/development.md, "History limits"): the reply list shows only the latest
# REPLIES_COUNT replies, and "Messages" only the latest MESSAGES_COUNT messages. Both
# must open fast. Tool output can fill the recent window above, so a wider one is read only
# when the narrower one holds too few. Count items; do not raise sizes instead.
LONG_TRANSCRIPT_BYTES = 32 * 1024 * 1024
LONG_TRANSCRIPT_ENTRIES = 50000
WIDEST_TRANSCRIPT_BYTES = 256 * 1024 * 1024
RECORD_BYTES = 32 * 1024 * 1024
REPLIES_TOTAL_BYTES = 8 * 1024 * 1024  # Encoded; the Lua side accepts 12 MiB.
REPLIES_COUNT = 25
REPLY_BYTES = 4 * 1024 * 1024
BINDING_VERSION = 1
CODEX_ROLLOUT = re.compile(
    r"^rollout-(\d{4})-(\d{2})-(\d{2})T\d{2}-\d{2}-\d{2}-"
    r"([0-9a-fA-F-]{36})(?:_([0-9a-fA-F-]{36}))?\.jsonl$"
)
ANSI_ESCAPE = re.compile(
    r"\x1b(?:\][^\x07]*(?:\x07|\x1b\\)|\[[0-?]*[ -/]*[@-~]|[PX^_].*?\x1b\\|[@-_])"
)


class ReplyError(Exception):
    """A stale, mismatched, unsafe, or unsupported session binding."""


class ReplyTimeout(ReplyError):
    """A check did not finish in time, so its answer is unknown."""


def _require_token(value: Any, label: str, maximum: int = 512) -> str:
    if not isinstance(value, str) or not value or len(value) > maximum:
        raise ReplyError("missing or invalid " + label)
    # Printable ASCII, such as every message ID, holds none. A long transcript checks thousands.
    if not (value.isascii() and value.isprintable()) and any(unicodedata.category(char) == "Cc" for char in value):
        raise ReplyError(label + " contains control characters")
    if not value.strip():
        raise ReplyError("missing or invalid " + label)
    return value


def _process_start_identity(pid: int) -> str:
    if pid <= 0:
        raise ReplyError("PID must be a positive integer")

    if sys.platform.startswith("linux"):
        try:
            with open("/proc/{}/stat".format(pid), "r", encoding="ascii") as process_stat:
                data = process_stat.read(8192)
            close = data.rfind(")")
            if close < 0:
                raise ReplyError("cannot identify foreground process start")
            fields = data[close + 2 :].split()
            if len(fields) <= 19 or fields[0] == "Z":
                raise ReplyError("foreground process is no longer running")
            return "linux:{}".format(fields[19])
        except FileNotFoundError:
            raise ReplyError("foreground process is no longer running")
        except OSError as error:
            raise ReplyError("cannot identify foreground process: {}".format(error))

    if sys.platform == "darwin":
        # Public libproc API: sys/proc_info.h PROC_PIDTBSDINFO / proc_bsdinfo.
        # Avoid executing setuid /bin/ps, which macOS forbids inside a sandbox.
        import ctypes
        import errno

        class ProcBsdInfo(ctypes.Structure):
            _fields_ = [(name, ctypes.c_uint32) for name in (
                "flags", "status", "xstatus", "pid", "ppid", "uid", "gid",
                "ruid", "rgid", "svuid", "svgid", "reserved")]
            _fields_ += [("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32)]
            _fields_ += [(name, ctypes.c_uint32) for name in (
                "nfiles", "pgid", "pjobc", "tdev", "tpgid")]
            _fields_ += [("nice", ctypes.c_int32), ("start_sec", ctypes.c_uint64),
                         ("start_usec", ctypes.c_uint64)]

        try:
            library = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
            query = library.proc_pidinfo
            query.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
            query.restype = ctypes.c_int
            info = ProcBsdInfo()
            size = query(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info))
            error = ctypes.get_errno()
        except (OSError, AttributeError) as error:
            raise ReplyError("cannot identify foreground process: {}".format(error))
        if size == 0 and error in (errno.ESRCH, errno.ENOENT):
            raise ReplyError("foreground process is no longer running")
        if size != ctypes.sizeof(info):
            raise ReplyError("cannot identify foreground process via libproc: " + (os.strerror(error) if error else "unexpected result size"))
        if info.status == 5:  # SZOMB
            raise ReplyError("foreground process is no longer running")
        if info.pid != pid or info.uid != os.geteuid() or not info.start_sec:
            raise ReplyError("foreground process identity or owner changed")
        return "darwin:{}:{}".format(info.start_sec, info.start_usec)

    if os.name == "nt":
        try:
            import ctypes
            from ctypes import wintypes

            class FILETIME(ctypes.Structure):
                _fields_ = [("low", wintypes.DWORD), ("high", wintypes.DWORD)]

            kernel = ctypes.WinDLL("kernel32", use_last_error=True)
            handle = kernel.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
            if not handle:
                raise ReplyError("foreground process is no longer running")
            try:
                created = FILETIME()
                exited = FILETIME()
                kernel_time = FILETIME()
                user_time = FILETIME()
                if not kernel.GetProcessTimes(
                    handle,
                    ctypes.byref(created),
                    ctypes.byref(exited),
                    ctypes.byref(kernel_time),
                    ctypes.byref(user_time),
                ):
                    raise ReplyError("cannot identify foreground process start")
                code = wintypes.DWORD()
                if not kernel.GetExitCodeProcess(handle, ctypes.byref(code)) or code.value != 259:
                    raise ReplyError("foreground process is no longer running")
                start = (created.high << 32) | created.low
                return "windows:{}".format(start)
            finally:
                kernel.CloseHandle(handle)
        except ReplyError:
            raise
        except Exception as error:
            raise ReplyError("cannot identify foreground process: {}".format(error))

    raise ReplyError("process start identity is unsupported on this platform")


def _state_directory() -> Path:
    override = os.environ.get("REX_ANNOTATION_STATE_DIR")
    if override:
        state_home = Path(override).expanduser()
    else:
        xdg_state = os.environ.get("XDG_STATE_HOME")
        state_home = Path(xdg_state).expanduser() if xdg_state else Path.home() / ".local" / "state"
    if not state_home.is_absolute():
        raise ReplyError("state directory must be an absolute path")
    try:
        state_home.mkdir(mode=0o700, parents=True, exist_ok=True)
        if state_home.is_symlink() or not state_home.is_dir():
            raise ReplyError("state directory must be a real directory")
        directory = state_home / "rex-annotation" / "reply-bindings"
        for path in (directory.parent, directory):
            try:
                path.mkdir(mode=0o700)
            except FileExistsError:
                pass
            if path.is_symlink() or not path.is_dir():
                raise ReplyError("reply binding directory must not be a symlink")
            info = path.stat()
            if hasattr(os, "geteuid") and info.st_uid != os.geteuid():
                raise ReplyError("reply binding directory is not owned by this user")
            os.chmod(str(path), 0o700)
        return directory
    except ReplyError:
        raise
    except OSError as error:
        raise ReplyError("cannot create private reply binding directory: {}".format(error))


def _binding_path(directory: Path, pid: int, start_identity: str) -> Path:
    key = hashlib.sha256((str(pid) + ":" + start_identity).encode("utf-8")).hexdigest()
    return directory / (str(pid) + "-" + key[:32] + ".json")


def _atomic_write(path: Path, record: Dict[str, Any]) -> None:
    import tempfile  # Slow to load, and reading never needs it.

    directory = path.parent
    fd, temporary_name = tempfile.mkstemp(prefix=".binding-", dir=str(directory))
    temporary = Path(temporary_name)
    try:
        if hasattr(os, "fchmod"):
            os.fchmod(fd, 0o600)
        else:
            os.chmod(temporary, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as stream:
            json.dump(record, stream, ensure_ascii=False, separators=(",", ":"))
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(str(temporary), str(path))
        try:
            directory_fd = os.open(str(directory), os.O_RDONLY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
        except OSError:
            pass
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def _read_binding(path: Path) -> Dict[str, Any]:
    try:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or path.is_symlink():
            raise ReplyError("reply binding is not a regular file")
        if hasattr(os, "geteuid") and info.st_uid != os.geteuid():
            raise ReplyError("reply binding is not owned by this user")
        if stat.S_IMODE(info.st_mode) & 0o077:
            raise ReplyError("reply binding permissions are not private")
        flags = os.O_RDONLY
        if hasattr(os, "O_NOFOLLOW"):
            flags |= os.O_NOFOLLOW
        fd = os.open(str(path), flags)
        with os.fdopen(fd, "rb") as stream:
            raw = stream.read(65537)
        if len(raw) > 65536:
            raise ReplyError("reply binding metadata is oversized")
        record = json.loads(raw.decode("utf-8"))
        if not isinstance(record, dict) or record.get("version") != BINDING_VERSION:
            raise ReplyError("reply binding metadata is malformed or unsupported")
        return record
    except ReplyError:
        raise
    except FileNotFoundError:
        raise ReplyError("no active reply binding for this PID")
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise ReplyError("cannot read reply binding: {}".format(error))


def _transcript_lines(stream: Any, size: int, max_bytes: int, keep_first: bool):
    """Yield (record number, raw line) for the newest max_bytes of a transcript.

    Only the first `size` bytes are read, so an agent that keeps writing cannot add a
    half-written record. A skipped prefix shows as a jump in the numbers.
    """
    number, position = 1, 0
    if keep_first and size > max_bytes:
        header = stream.readline(max_bytes + 1)
        if len(header) > max_bytes or not header.endswith(b"\n"):
            raise ReplyError("Codex session metadata exceeds the read limit")
        yield number, header
        number, position = 2, len(header)
    start = max(position, size - (max_bytes - position))
    if start > position:
        number += 1
        stream.seek(start - 1)
        # Drop the rest of a record that began before the window.
        while True:
            chunk = stream.readline(1024 * 1024)
            if not chunk or chunk.endswith(b"\n"):
                break
        start = stream.tell()
        if start >= size:
            raise ReplyError("latest transcript record exceeds {} MiB".format(max_bytes // (1024 * 1024)))
    remaining = size - start
    while remaining > 0:
        line = stream.readline(min(remaining, RECORD_BYTES + 1))
        if not line:
            raise ReplyError("transcript changed while it was read")
        if len(line) > RECORD_BYTES:
            raise ReplyError("transcript record exceeds the read limit")
        remaining -= len(line)
        yield number, line
        number += 1


def _parse_record(number: int, raw_line: bytes) -> Dict[str, Any]:
    try:
        line = raw_line.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ReplyError("transcript is not valid UTF-8: {}".format(error))
    line = line[:-1] if line.endswith("\n") else line
    line = line[:-1] if line.endswith("\r") else line
    if not line:
        raise ReplyError("transcript has an empty entry at line {}".format(number))
    try:
        entry = json.loads(line)
    except json.JSONDecodeError as error:
        raise ReplyError("malformed transcript entry at line {}: {}".format(number, error))
    if not isinstance(entry, dict) or not isinstance(entry.get("type"), str):
        raise ReplyError("malformed transcript entry at line {}".format(number))
    return entry


def _pick(source: Dict[str, Any], names: Tuple[str, ...]) -> Dict[str, Any]:
    return {name: source[name] for name in names if name in source}


def _slim_blocks(content: Any, names: Tuple[str, ...]) -> Any:
    if not isinstance(content, list):
        return content
    return [_pick(block, names) if isinstance(block, dict) else block for block in content]


CLAUDE_FIELDS = ("type", "subtype", "uuid", "parentUuid", "logicalParentUuid", "sessionId", "session_id",
                 "timestamp", "isSidechain", "teamName", "agentId", "isMeta", "isCompactSummary",
                 "isVisibleInTranscriptOnly", "sourceToolUseID", "turnCompanion", "apiBlockIndex", "leafUuid")
CLAUDE_BLOCK_FIELDS = ("type", "text", "id", "tool_use_id")


def _slim_claude(entry: Dict[str, Any]) -> Dict[str, Any]:
    slim = _pick(entry, CLAUDE_FIELDS)
    message, attachment = entry.get("message"), entry.get("attachment")
    if entry["type"] in ("assistant", "user") and message is not None:
        slim["message"] = message
        if isinstance(message, dict):
            slim["message"] = _pick(message, ("role", "id", "isMeta", "content"))
            slim["message"]["content"] = _slim_blocks(message.get("content"), CLAUDE_BLOCK_FIELDS)
    if isinstance(attachment, dict) and attachment.get("type") == "queued_command":
        slim["attachment"] = _pick(attachment, ("type", "origin", "commandMode", "prompt"))
        slim["attachment"]["prompt"] = _slim_blocks(attachment.get("prompt"), CLAUDE_BLOCK_FIELDS)
    return slim


def _slim_codex(entry: Dict[str, Any]) -> Dict[str, Any]:
    slim = _pick(entry, ("type", "timestamp", "channel", "phase"))
    payload = entry.get("payload")
    if not isinstance(payload, dict):
        slim["payload"] = payload
        return slim
    slim["payload"] = _pick(payload, ("type", "id", "role"))
    if (entry["type"] == "response_item" and payload.get("type") == "message"
            and payload.get("role") in ("user", "assistant")):
        # A record without an id is named by the hash of all of it, so take that now.
        found = payload.get("id") or entry.get("id")
        slim["payload"].update(_pick(payload, ("channel", "phase")))
        slim["payload"]["id"] = found if isinstance(found, str) else _entry_hash(entry)
        slim["payload"]["content"] = _slim_blocks(payload.get("content"), ("type", "text", "refusal"))
    return slim


def _slim_agy(entry: Dict[str, Any]) -> Dict[str, Any]:
    return entry if entry["type"] in ("USER_INPUT", "PLANNER_RESPONSE") else {"type": entry["type"]}


# Tool output, images and hidden reasoning fill most of a transcript and are never listed.
# Each record keeps only the fields its reader uses, so a long history needs little memory.
SLIM_RECORD = {"claude": _slim_claude, "codex": _slim_codex, "agy": _slim_agy}


# Claude also logs its own requests and file states, often as a third of a long transcript.
# Such a record starts with its type, so it can be passed over without parsing it.
CLAUDE_RECORD_TYPE = re.compile(rb'\{"type":"([A-Za-z-]+)"')
CLAUDE_READ_TYPES = (b"assistant", b"user", b"summary", b"system", b"attachment", b"progress", b"last-prompt")


def _unused_record(agent: str, line: bytes) -> bool:
    kind = CLAUDE_RECORD_TYPE.match(line) if agent == "claude" else None
    return kind is not None and kind.group(1) not in CLAUDE_READ_TYPES


def _read_entries(path_text: str, agent: str, max_bytes: int,
                  max_entries: Optional[int]) -> Tuple[List[Dict[str, Any]], bool]:
    """Return the newest useful records of a transcript, and whether older ones were left out.

    Codex also keeps its first record, which names the session.
    """
    path = Path(path_text)
    if not path.is_absolute() or path.suffix != ".jsonl":
        raise ReplyError("registered transcript path must be an absolute .jsonl file")
    keep_first = agent == "codex"
    slim = SLIM_RECORD[agent]
    try:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or path.is_symlink():
            raise ReplyError("registered transcript is not a regular file")
        if hasattr(os, "geteuid") and info.st_uid != os.geteuid():
            raise ReplyError("registered transcript is not owned by this user")
        flags = os.O_RDONLY
        if hasattr(os, "O_NOFOLLOW"):
            flags |= os.O_NOFOLLOW
        fd = os.open(str(path), flags)
        with os.fdopen(fd, "rb") as stream:
            size = os.fstat(stream.fileno()).st_size
            lines = _transcript_lines(stream, size, max_bytes, keep_first)
            first = next(lines, None) if keep_first else None
            if max_entries is not None:
                # Pick the newest records before parsing, so a bad older one does not matter.
                lines = collections.deque(lines, maxlen=max_entries)
            entries = [] if first is None else [slim(_parse_record(*first))]
            previous, truncated = len(entries), False
            for number, line in lines:
                truncated = truncated or number != previous + 1
                previous = number
                if not _unused_record(agent, line):
                    entries.append(slim(_parse_record(number, line)))
            return entries, truncated
    except ReplyError:
        raise
    except FileNotFoundError:
        raise ReplyError("registered transcript is stale or missing")
    except OSError as error:
        raise ReplyError("cannot read registered transcript: {}".format(error))


CONTROL_CHARACTER = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")  # Unicode Cc, except newline and tab.


def _clean_visible_text(text: str) -> str:
    text = ANSI_ESCAPE.sub("", text)
    if CONTROL_CHARACTER.search(text):
        raise ReplyError("visible assistant text contains control characters")
    return text


def _timestamp_key(timestamp: Any) -> _datetime.datetime:
    if not isinstance(timestamp, str) or not timestamp:
        raise ReplyError("assistant transcript entry has no timestamp")
    _require_token(timestamp, "assistant timestamp", 128)
    try:
        parsed = _datetime.datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
    except ValueError as error:
        raise ReplyError("assistant timestamp is malformed: {}".format(error))
    if parsed.tzinfo is None:
        raise ReplyError("assistant timestamp must include a timezone")
    return parsed.astimezone(_datetime.timezone.utc)


def _make_reply(reply_id: str, timestamp: Any, text: str, order: int) -> Tuple[_datetime.datetime, int, Dict[str, str]]:
    reply_id = _require_token(reply_id, "assistant reply id", 512)
    timestamp_text = _require_token(timestamp, "assistant timestamp", 128)
    key = _timestamp_key(timestamp_text)
    visible = _clean_visible_text(text)
    if not visible.strip():
        raise ReplyError("assistant transcript entry contains no visible text")
    return key, order, {"id": reply_id, "timestamp": timestamp_text, "text": visible}


def _claude_session_matches(entries: List[Dict[str, Any]], path: Path, conversation_id: str) -> None:
    seen = set()
    for entry in entries:
        # Claude JSONL can carry both fields with different values. sessionId
        # identifies the transcript row; session_id is only a fallback.
        value = entry.get("sessionId")
        if value is None:
            value = entry.get("session_id")
        if value is not None and not (isinstance(value, str) and value in seen):
            seen.add(_require_token(value, "Claude transcript session id", 512))
    if seen and seen != {conversation_id}:
        raise ReplyError("Claude transcript session id does not match the active binding")
    if not seen and path.stem != conversation_id:
        raise ReplyError("Claude transcript does not identify the bound session")
    if not entries and path.stem != conversation_id:
        raise ReplyError("empty Claude transcript path does not identify the bound session")


def _claude_main_entry(entry: Dict[str, Any]) -> bool:
    return not entry.get("isSidechain") and not entry.get("teamName")


def _claude_tool_context(entry: Dict[str, Any]) -> bool:
    """Text Claude Code adds around a tool call: a loaded skill's instructions or an image's size.

    It can sit between two blocks of one API response, so it is a chain link, not a turn.
    """
    if entry.get("type") != "user" or entry.get("isMeta") is not True:
        return False
    source, message = entry.get("sourceToolUseID"), entry.get("message")
    if entry.get("turnCompanion") is not True and not (isinstance(source, str) and source):
        return False
    content = message.get("content") if isinstance(message, dict) else None
    return isinstance(content, (str, list)) and not any(
        isinstance(block, dict) and block.get("type") == "tool_result" for block in content)


def _claude_conversation_entry(entry: Dict[str, Any]) -> bool:
    return entry.get("type") in ("assistant", "user", "summary") and not _claude_tool_context(entry)


def _validate_claude_graph(entries: List[Dict[str, Any]], allow_truncated_prefix: bool = False) -> Set[str]:
    """Prove one active conversation, allowing typed parallel-tool fan-out.

    Claude streams one assistant record per content block with the same API
    message.id. Each tool_result can point to its own call instead of the last
    streamed block. Collapse these explicitly identified response members before
    checking for forks. A native last-prompt leaf may select a branch; file order
    and timestamps never do.
    """
    nodes = {}
    conversation_writers = set()
    for entry in entries:
        kind = entry.get("type")
        if not _claude_main_entry(entry) or kind not in ("assistant", "user", "summary", "system", "attachment", "progress"):
            continue
        if kind in ("system", "attachment", "progress") and "uuid" not in entry:
            continue  # Non-chain metadata carries no conversation identity.
        uid = _require_token(entry.get("uuid"), "Claude message id", 512)
        if uid in nodes:
            raise ReplyError("Claude transcript repeats a message id")
        if "parentUuid" not in entry:
            raise ReplyError("Claude transcript has no parent link; refusing to guess its branch")
        nodes[uid] = entry
        if kind in ("assistant", "user"):
            agent_id = entry.get("agentId")
            if agent_id is not None:
                agent_id = _require_token(agent_id, "Claude writer id", 512)
            conversation_writers.add(agent_id)
    if len(conversation_writers) > 1:
        raise ReplyError("Claude transcript contains different conversation writers")

    parents = {}
    external_parents = {}
    logical_links = set()
    for uid, entry in nodes.items():
        parent = entry["parentUuid"]
        # The explicit logical link joins archived history across compaction.
        # Summary text is never exported; this does not infer an active leaf.
        if parent is None and entry.get("type") == "system" and entry.get("subtype") == "compact_boundary":
            parent = entry.get("logicalParentUuid")
            if parent is not None:
                logical_links.add(uid)
        if parent is not None:
            parent = _require_token(parent, "Claude parent message id", 512)
            if parent not in nodes:
                if not allow_truncated_prefix:
                    raise ReplyError("Claude transcript has an unresolved parent link")
                parent = external_parents.setdefault(parent, object())
        parents[uid] = parent
    for parent in external_parents.values():
        nodes[parent] = {"type": "summary"}
        parents[parent] = None

    checked = set()
    for uid in nodes:
        path, on_path = [], set()
        current = uid
        while current is not None and current not in checked:
            if current in on_path:
                # A fork copies its parent's compacted history, and the copied boundary's
                # logical link can name its own descendant. Only that one link is cut: the
                # copied history then starts at the boundary. Any other cycle is refused.
                cut = [node for node in path[path.index(current):] if node in logical_links]
                if len(cut) != 1:
                    raise ReplyError("Claude transcript has a parent cycle")
                parents[cut[0]] = None
                break
            path.append(current)
            on_path.add(current)
            current = parents[current]
        checked.update(path)

    # Opaque records can carry chain links or be unrelated progress/status
    # leaves. Follow their explicit parents to the nearest conversation record;
    # their presence alone must neither create nor hide a conversational fork.
    conversation = {uid: entry for uid, entry in nodes.items() if _claude_conversation_entry(entry)}
    resolved = {}

    def conversation_parent(uid):
        trail = []
        while uid is not None and uid not in conversation and uid not in resolved:
            trail.append(uid)
            uid = parents[uid]
        ancestor = resolved.get(uid, uid)
        for opaque in trail:
            resolved[opaque] = ancestor
        return ancestor

    conversation_parents = {uid: conversation_parent(parents[uid]) for uid in conversation}
    source_nodes, source_parents = nodes, parents
    nodes, parents = conversation, conversation_parents
    groups = {uid: ("entry", uid) for uid in nodes}
    response_writers = {}
    block_indices = {}
    tool_owners = {}

    def writer(entry):
        return (entry.get("agentId"), entry.get("teamName"))

    for uid, entry in nodes.items():
        if entry.get("type") != "assistant":
            continue
        message = entry.get("message")
        if not isinstance(message, dict) or message.get("role") != "assistant":
            raise ReplyError("Claude assistant transcript entry is malformed")
        response = message.get("id")
        if response is not None:
            response = _require_token(response, "Claude API response id", 512)
            group = ("response", response)
            if group in response_writers and response_writers[group] != writer(entry):
                raise ReplyError("Claude response fragments have different writers")
            response_writers[group] = writer(entry)
            groups[uid] = group
            if "apiBlockIndex" in entry:
                index = entry["apiBlockIndex"]
                if isinstance(index, bool) or not isinstance(index, int) or index < 0:
                    raise ReplyError("Claude response block index is malformed")
                indices = block_indices.setdefault(group, set())
                if index in indices:
                    raise ReplyError("Claude transcript repeats a response block index")
                indices.add(index)
        content = message.get("content")
        for block in content if isinstance(content, list) else []:
            if not isinstance(block, dict) or block.get("type") != "tool_use" or block.get("id") is None:
                continue
            call = _require_token(block["id"], "Claude tool call id", 512)
            if call in tool_owners:
                raise ReplyError("Claude transcript repeats a tool call id")
            tool_owners[call] = uid

    results = {}
    boundary_roots = set(external_parents.values())
    answered = set()
    for uid, entry in nodes.items():
        message = entry.get("message")
        content = message.get("content") if isinstance(message, dict) else None
        if entry.get("type") != "user" or not isinstance(content, list) or not content:
            continue
        tool_results = [block for block in content if isinstance(block, dict) and block.get("type") == "tool_result"]
        if not tool_results:
            continue
        owners = set()
        for block in tool_results:
            call = _require_token(block.get("tool_use_id"), "Claude tool result id", 512)
            owner = tool_owners.get(call)
            # At the tail boundary the parent and its call may both be
            # outside the read window. Keep the result as a standalone,
            # non-exported node; never invent an owner in retained history.
            if owner is None and parents[uid] in boundary_roots and message.get("role") == "user":
                group = groups[uid]
            elif owner is None or writer(entry) != writer(nodes[owner]) or message.get("role") != "user":
                raise ReplyError("Claude tool result has no matching response")
            else:
                group = groups[owner]
            if call in answered:
                raise ReplyError("Claude transcript repeats a tool result")
            answered.add(call)
            owners.add(group)
        if len(owners) != 1:
            raise ReplyError("Claude tool result spans different responses")
        response_group = owners.pop()
        if response_group == groups[uid]:
            continue  # All calls were outside the retained transcript.
        results[uid] = response_group
        # Native tool-result messages can also contain text/image context.
        # Their matched call IDs establish provenance, not block purity. A user
        # message with no tool results remains a separate conversation node.
        groups[uid] = response_group
    for uid, response_group in results.items():
        parent = parents[uid]
        # tool_use_id identifies the call; parentUuid is a conversation edge and
        # may name another fragment/result of that SAME response (including a
        # result containing multiple calls). Never attach across responses.
        if parent is None or groups[parent] != response_group:
            raise ReplyError("Claude tool result does not match its parent response")

    # A shared API id alone cannot combine two independently rooted responses.
    heads = {}
    for uid, entry in nodes.items():
        group, parent = groups[uid], parents[uid]
        if entry.get("type") == "assistant" and (parent is None or groups[parent] != group):
            heads[group] = heads.get(group, 0) + 1
            if heads[group] > 1:
                raise ReplyError("Claude transcript has an ambiguous active branch")

    children, incoming = {}, {}
    for uid, parent in parents.items():
        group = groups[uid]
        if parent is None or groups[parent] == group:
            continue
        parent_group = groups[parent]
        children.setdefault(parent_group, set()).add(group)
        incoming.setdefault(group, set()).add(parent_group)
        if len(incoming[group]) > 1:
            raise ReplyError("Claude transcript has an ambiguous active branch")

    all_groups = set(groups.values())
    roots = all_groups - set(incoming)
    has_forks = any(len(children_for_parent) > 1 for children_for_parent in children.values())
    active_groups = all_groups
    if all_groups and (has_forks or len(roots) != 1):
        # last-prompt.leafUuid is Claude's persisted active-branch checkpoint.
        # It can name an opaque record, so follow its parents to the nearest
        # conversation node. Without a unique path through that checkpoint,
        # continue to fail closed rather than guessing by append order.
        marker = next((entry for entry in reversed(entries) if entry.get("type") == "last-prompt"), None)
        leaf = marker.get("leafUuid") if marker is not None else None
        try:
            leaf = _require_token(leaf, "Claude active leaf id", 512) if leaf is not None else None
        except ReplyError:
            leaf = None
        active_group = None
        current = leaf
        seen = set()
        while current is not None and current not in seen:
            if current in conversation:
                active_group = groups.get(current)
                break
            if current not in source_nodes:
                break
            seen.add(current)
            current = source_parents.get(current)
        if active_group not in all_groups:
            raise ReplyError("Claude transcript has an ambiguous active branch")

        group_parents = {child: next(iter(parents_for_child))
                         for child, parents_for_child in incoming.items() if parents_for_child}
        ancestors = []
        current = active_group
        seen = set()
        while current is not None:
            if current in seen:
                raise ReplyError("Claude transcript has a disconnected or cyclic conversation")
            seen.add(current)
            ancestors.append(current)
            current = group_parents.get(current)
        active_path = list(reversed(ancestors))

        # The marker can identify the branch before it, but not a later fork.
        # Extend only through a unique suffix; a second unresolved fork is unsafe.
        current = active_group
        while children.get(current):
            children_after_marker = children[current]
            if len(children_after_marker) != 1:
                raise ReplyError("Claude transcript has an ambiguous active branch")
            current = next(iter(children_after_marker))
            if current in seen:
                raise ReplyError("Claude transcript has a disconnected or cyclic conversation")
            seen.add(current)
            active_path.append(current)
        active_groups = set(active_path)
    elif all_groups:
        reached = set()
        current = next(iter(roots), None)
        while current is not None and current not in reached:
            reached.add(current)
            current = next(iter(children.get(current, ())), None)
        if reached != all_groups:
            raise ReplyError("Claude transcript has a disconnected or cyclic conversation")

    # Return only IDs on the proven active path; reply parsing still validates
    # every branch before filtering the visible results.
    return {uid for uid, group in groups.items() if group in active_groups}


USER_REQUEST_TAG = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.S)


def _clean_prompt_snippet(raw: Any) -> Optional[str]:
    if not isinstance(raw, str):
        return None
    match = USER_REQUEST_TAG.search(raw)
    text = match.group(1) if match else raw
    text = ANSI_ESCAPE.sub("", text)
    text = "".join(" " if unicodedata.category(ch) == "Cc" else ch for ch in text)
    text = re.sub(r"\s+", " ", text).strip()
    if not text:
        return None
    return text[:240]


SYSTEM_REMINDER = re.compile(r"<system-reminder>.*?</system-reminder>", re.S)
PASTED_CONTENT_TAG = re.compile(r"<pasted_content\b[^>\n]*>\n?|\n?</pasted_content\b[^>\n]*>")
# Agents write these as user-role records, but the person did not type them.
# The Codex shapes come from its documented rollout format, not a local sample.
INJECTED_USER_PREFIXES = {
    "claude": ("<task-notification", "<command-name>", "<command-message>", "<command-args>",
               "<local-command-", "<bash-input>", "<bash-stdout>", "<bash-stderr>",
               "[Request interrupted by user", "<user-prompt-submit-hook>"),
    "codex": ("<environment_context>", "<user_instructions>", "# AGENTS.md instructions",
              "<turn_aborted>", "<user_shell_command>"),
    "agy": (),
}
MESSAGE_TEXT_BYTES = 256 * 1024
MESSAGES_TOTAL_BYTES = 4 * 1024 * 1024
MESSAGES_COUNT = 25


def _typed_message_text(agent: str, raw: Any) -> Optional[str]:
    """Return a message the person typed, with its lines kept, or None."""
    if not isinstance(raw, str):
        return None
    text = raw.replace("\r\n", "\n").replace("\r", "\n")
    if agent == "agy":
        match = USER_REQUEST_TAG.search(text)
        if match:
            text = match.group(1)
    text = SYSTEM_REMINDER.sub("", text)
    text = PASTED_CONTENT_TAG.sub("", text)
    text = ANSI_ESCAPE.sub("", text)
    text = "".join(ch for ch in text if ch in "\n\t" or unicodedata.category(ch) != "Cc").strip()
    if not text or text.startswith(INJECTED_USER_PREFIXES.get(agent, ())):
        return None
    return text


CODEX_LONE_TAG = re.compile(r"</?[A-Za-z][\w-]*(?:\s[^>]*)?>")
CODEX_ELEMENT_START = re.compile(r"<([A-Za-z][\w-]*)(?:\s[^>]*)?>")


def _codex_context_block(text: str) -> bool:
    """Codex sends context (skills, review actions, plugins, notifications) as user-role
    blocks that are one XML-style element, and wraps a pasted image in lone tags."""
    text = text.strip()
    if CODEX_LONE_TAG.fullmatch(text):
        return True
    match = CODEX_ELEMENT_START.match(text)
    return bool(match) and text.endswith("</{}>".format(match.group(1)))


def _make_message(message_id: Any, timestamp: Any, text: str, order: int):
    try:
        message_id = _require_token(message_id, "user message id", 512)
    except ReplyError:
        return None  # Without an id the message cannot be listed; replies still load.
    try:
        key = _timestamp_key(timestamp)
    except ReplyError:
        # Unknown time: list it without an age; read_conversation places it by transcript order.
        key, timestamp = None, ""
    return key, order, {"id": message_id, "timestamp": timestamp, "text": text}


def _record_message(messages: Optional[list], message_id: Any, timestamp: Any, text: str, order: int) -> None:
    if messages is None:
        return
    item = _make_message(message_id, timestamp, text, order)
    if item:
        messages.append(item)


def _entry_hash(entry: Dict[str, Any]) -> str:
    return hashlib.sha256(json.dumps(entry, ensure_ascii=False, sort_keys=True).encode("utf-8")).hexdigest()


def cap_messages(messages: List[Dict[str, Any]], total_bytes: int = MESSAGES_TOTAL_BYTES,
                 message_bytes: int = MESSAGE_TEXT_BYTES, count: int = MESSAGES_COUNT):
    """Keep the newest messages that fit. Return (oldest-first list, whether older ones were cut)."""
    kept, used = [], 0
    for message in reversed(messages):
        item = dict(message)
        encoded = item["text"].encode("utf-8")
        if len(encoded) > message_bytes:
            item["text"] = encoded[:message_bytes].decode("utf-8", "ignore")
            item["truncated"] = True
        size = len(item["text"].encode("utf-8"))
        if used + size > total_bytes or len(kept) >= count:
            return list(reversed(kept)), True
        used += size
        kept.append(item)
    return list(reversed(kept)), False


def cap_replies(replies: List[Dict[str, Any]], last: Optional[Dict[str, Any]]):
    """Keep the newest replies that fit. Return them and `last` counted against them."""
    kept, used = [], 0
    for reply in reversed(replies):
        size = len(json.dumps(reply, ensure_ascii=False).encode("utf-8"))
        if len(reply["text"].encode("utf-8")) > REPLY_BYTES:
            if not kept:
                raise ReplyError("latest reply exceeds 4 MiB")
            break
        if kept and (used + size > REPLIES_TOTAL_BYTES or len(kept) >= REPLIES_COUNT):
            break
        used += size
        kept.append(reply)
    dropped = len(replies) - len(kept)
    if last is not None and dropped:
        last = {**last, "afterReplies": max(0, last["afterReplies"] - dropped)}
    return list(reversed(kept)), last


def _claude_text(content: Any) -> Optional[str]:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = [b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text" and isinstance(b.get("text"), str)]
        return "\n".join(parts) if parts else None
    return None


CLAUDE_COMMAND_NAME = re.compile(r"<command-name>\s*(/[^<\s]+)\s*</command-name>")
CLAUDE_COMMAND_ARGS = re.compile(r"<command-args>(.*?)</command-args>", re.S)


def _claude_command_text(raw: Any) -> Optional[str]:
    """'/name text' for a slash-command record, or None when the record is not one."""
    if not isinstance(raw, str) or not raw.lstrip().startswith(("<command-message>", "<command-name>")):
        return None
    name = CLAUDE_COMMAND_NAME.search(raw)
    if not name:
        return None
    args = CLAUDE_COMMAND_ARGS.search(raw)
    args = args.group(1).strip() if args else ""
    return name.group(1) + (" " + args if args else "")


def _claude_commands_sent(entries: List[Dict[str, Any]]) -> Set[str]:
    """Slash commands the agent received: Claude Code follows each with its expanded
    instructions (isMeta). A built-in local command gets <local-command-stdout> instead."""
    expanded, local = set(), set()
    for entry in entries:
        parent = entry.get("parentUuid")
        if entry.get("type") != "user" or not isinstance(parent, str):
            continue
        message = entry.get("message")
        text = _claude_text(message.get("content")) if isinstance(message, dict) else None
        if isinstance(text, str) and text.lstrip().startswith("<local-command-"):
            local.add(parent)
        elif entry.get("isMeta"):
            expanded.add(parent)
    return expanded - local


def _claude_reaches_active(entry: Dict[str, Any], by_uuid: Dict[str, Dict[str, Any]], active: Set[str]) -> bool:
    """Follow an attachment's parent links to the nearest conversation record."""
    seen = set()
    parent = entry.get("parentUuid")
    while isinstance(parent, str) and parent not in seen:
        if parent in active:
            return True
        seen.add(parent)
        node = by_uuid.get(parent)
        if node is None or _claude_conversation_entry(node):
            return False
        parent = node.get("parentUuid")
    return False


def _claude_queued_prompt(entry: Dict[str, Any]) -> Optional[str]:
    """A message the person sent while Claude was working is stored as an attachment."""
    attachment = entry.get("attachment")
    if not isinstance(attachment, dict) or attachment.get("type") != "queued_command":
        return None
    origin = attachment.get("origin")
    kind = origin.get("kind", "human") if isinstance(origin, dict) else "human"
    if attachment.get("commandMode", "prompt") != "prompt" or kind != "human":
        return None
    return _claude_text(attachment.get("prompt"))


def _claude_replies(path: Path, conversation_id: str, entries: List[Dict[str, Any]], truncated: bool = False,
                    include_prompts: bool = False, messages: Optional[list] = None, keyed: bool = False):
    _claude_session_matches(entries, path, conversation_id)
    active_message_ids = _validate_claude_graph(entries, allow_truncated_prefix=truncated)

    replies_with_order = []
    used_ids = set()
    last_prompt = None
    by_uuid = {entry["uuid"]: entry for entry in entries if isinstance(entry.get("uuid"), str)}
    commands_sent = _claude_commands_sent(entries) if include_prompts or messages is not None else set()
    for order, entry in enumerate(entries):
        if ((include_prompts or messages is not None) and entry.get("type") == "attachment"
                and _claude_main_entry(entry) and _claude_reaches_active(entry, by_uuid, active_message_ids)):
            typed = _typed_message_text("claude", _claude_queued_prompt(entry))
            if typed:
                last_prompt = _clean_prompt_snippet(typed) or last_prompt
                _record_message(messages, entry.get("uuid"), entry.get("timestamp"), typed, order)
            continue
        if ((include_prompts or messages is not None) and entry.get("type") == "user"
                and entry.get("uuid") in active_message_ids and _claude_main_entry(entry)
                and not entry.get("isMeta") and not entry.get("isCompactSummary")
                and not entry.get("isVisibleInTranscriptOnly")):
            msg = entry.get("message")
            if isinstance(msg, dict) and msg.get("role") == "user" and not msg.get("isMeta"):
                raw = _claude_text(msg.get("content"))
                command = _claude_command_text(raw)
                if command is not None:  # Count a slash command only when the agent received it.
                    raw = command if entry.get("uuid") in commands_sent else None
                typed = _typed_message_text("claude", raw)
                if typed:
                    last_prompt = _clean_prompt_snippet(typed) or last_prompt
                    _record_message(messages, entry.get("uuid"), entry.get("timestamp"), typed, order)
        if entry.get("type") != "assistant" or not _claude_main_entry(entry):
            continue
        message = entry.get("message")
        if not isinstance(message, dict):
            raise ReplyError("Claude assistant transcript entry is malformed")
        if message.get("role") != "assistant" or entry.get("isMeta") or message.get("isMeta"):
            continue
        content = message.get("content")
        if not isinstance(content, list):
            continue
        text_parts = []
        for block in content:
            if not isinstance(block, dict):
                continue
            if block.get("type") == "text":
                value = block.get("text")
                if not isinstance(value, str):
                    raise ReplyError("Claude text block is malformed")
                text_parts.append(value)
        if not text_parts:
            continue
        text = _clean_visible_text("".join(text_parts))
        if not text.strip():
            continue
        reply_id = entry.get("uuid") or message.get("id")
        if not isinstance(reply_id, str) or not reply_id:
            reply_id = hashlib.sha256(
                json.dumps(entry, ensure_ascii=False, sort_keys=True).encode("utf-8")
            ).hexdigest()
        if reply_id in used_ids:
            raise ReplyError("Claude transcript has duplicate assistant reply ids")
        used_ids.add(reply_id)
        timestamp = entry.get("timestamp")
        reply = _make_reply(reply_id, timestamp, text, order)
        if include_prompts and last_prompt:
            reply[2]["prompt"] = last_prompt
        if entry.get("uuid") in active_message_ids:
            replies_with_order.append(reply)

    replies_with_order.sort(key=lambda item: (item[0], item[1]))
    return replies_with_order if keyed else [reply for _, _, reply in replies_with_order]


def _codex_session_matches(entries: List[Dict[str, Any]], conversation_id: str) -> None:
    session_ids = []
    for entry in entries:
        if entry.get("type") != "session_meta":
            continue
        payload = entry.get("payload")
        if not isinstance(payload, dict):
            raise ReplyError("Codex session metadata is malformed")
        session_id = payload.get("id")
        if session_id is None:
            raise ReplyError("Codex session metadata has no session id")
        session_ids.append(_require_token(session_id, "Codex transcript session id", 512))
    if not session_ids or any(session_id != conversation_id for session_id in session_ids):
        raise ReplyError("Codex transcript session id does not match the active binding")


def _codex_replies(conversation_id: str, entries: List[Dict[str, Any]],
                   include_prompts: bool = False, messages: Optional[list] = None, keyed: bool = False):
    _codex_session_matches(entries, conversation_id)
    if any(entry.get("type") == "event_msg" and isinstance(entry.get("payload"), dict)
           and entry["payload"].get("type") == "thread_rolled_back" for entry in entries):
        raise ReplyError("Codex transcript contains a rollback; active history reconstruction is unsupported, refusing undone replies")
    replies_with_order = []
    used_ids = set()
    last_prompt = None
    for order, entry in enumerate(entries):
        if entry.get("type") != "response_item":
            continue
        payload = entry.get("payload")
        if not isinstance(payload, dict):
            raise ReplyError("Codex response item is malformed")
        if payload.get("type") == "message" and payload.get("role") == "user":
            ucontent = payload.get("content")
            if (include_prompts or messages is not None) and isinstance(ucontent, list):
                parts = [b.get("text", "") for b in ucontent if isinstance(b, dict) and b.get("type") in ("input_text", "text")
                         and isinstance(b.get("text"), str) and not _codex_context_block(b["text"])]
                typed = _typed_message_text("codex", "\n".join(parts) if parts else None)
                if typed:
                    last_prompt = _clean_prompt_snippet(typed) or last_prompt
                    message_id = payload.get("id") or entry.get("id") or _entry_hash(entry)
                    _record_message(messages, message_id, entry.get("timestamp"), typed, order)
            continue
        if payload.get("type") != "message" or payload.get("role") != "assistant":
            continue
        channel = payload.get("channel", entry.get("channel"))
        if channel is not None and channel not in ("final", "commentary"):
            continue
        phase = payload.get("phase", entry.get("phase"))
        if phase is not None and phase not in ("final_answer", "partial_answer", "commentary", "final"):
            continue
        content = payload.get("content")
        if not isinstance(content, list):
            raise ReplyError("Codex assistant message content is malformed")
        text_parts = []
        for block in content:
            if not isinstance(block, dict):
                continue
            block_type = block.get("type")
            if block_type == "output_text":
                value = block.get("text")
            elif block_type == "refusal":
                value = block.get("refusal")
            else:
                continue
            if not isinstance(value, str):
                raise ReplyError("Codex visible text block is malformed")
            text_parts.append(value)
        if not text_parts:
            continue
        text = _clean_visible_text("".join(text_parts))
        if not text.strip():
            continue
        timestamp = entry.get("timestamp")
        reply_id = payload.get("id") or entry.get("id")
        if not isinstance(reply_id, str) or not reply_id:
            reply_id = hashlib.sha256(
                json.dumps(entry, ensure_ascii=False, sort_keys=True).encode("utf-8")
            ).hexdigest()
        if reply_id in used_ids:
            raise ReplyError("Codex transcript has duplicate assistant reply ids")
        used_ids.add(reply_id)
        item = _make_reply(reply_id, timestamp, text, order)
        if include_prompts and last_prompt:
            item[2]["prompt"] = last_prompt
        replies_with_order.append(item)
    replies_with_order.sort(key=lambda item: (item[0], item[1]))
    return replies_with_order if keyed else [reply for _, _, reply in replies_with_order]


def _agy_replies(conversation_id: str, entries: List[Dict[str, Any]],
                 include_prompts: bool = False, messages: Optional[list] = None, keyed: bool = False):
    replies_with_order = []
    used_ids = set()
    last_prompt = None
    for order, entry in enumerate(entries):
        if entry.get("type") == "USER_INPUT":
            if include_prompts or messages is not None:
                typed = _typed_message_text("agy", entry.get("content"))
                if typed:
                    last_prompt = _clean_prompt_snippet(typed) or last_prompt
                    step = entry.get("step_index")
                    if isinstance(step, int) and not isinstance(step, bool):
                        message_id = "{}:step-{}".format(conversation_id, step)
                    else:
                        message_id = _entry_hash(entry)
                    _record_message(messages, message_id, entry.get("created_at"), typed, order)
            continue
        if entry.get("type") != "PLANNER_RESPONSE":
            continue
        if entry.get("source") != "MODEL":
            continue
        if entry.get("status") not in (None, "DONE"):
            continue
        content = entry.get("content")
        if not isinstance(content, str) or not content.strip():
            continue
        normalized = content.replace("\r\n", "\n").replace("\r", "\n")
        text = _clean_visible_text(normalized)
        if not text.strip():
            continue
        step_index = entry.get("step_index")
        if isinstance(step_index, int) and not isinstance(step_index, bool):
            reply_id = "{}:step-{}".format(conversation_id, step_index)
        else:
            reply_id = hashlib.sha256(
                json.dumps(entry, ensure_ascii=False, sort_keys=True).encode("utf-8")
            ).hexdigest()
        if reply_id in used_ids:
            reply_id = "{}-{}".format(reply_id, order)
        used_ids.add(reply_id)
        timestamp = entry.get("created_at")
        item = _make_reply(reply_id, timestamp, text, order)
        if include_prompts and last_prompt:
            item[2]["prompt"] = last_prompt
        replies_with_order.append(item)
    replies_with_order.sort(key=lambda item: (item[0], item[1]))
    return replies_with_order if keyed else [reply for _, _, reply in replies_with_order]


def _ms_to_iso(value: Any) -> Optional[str]:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value <= 0:
        return None
    try:
        dt = _datetime.datetime.fromtimestamp(float(value) / 1000.0, tz=_datetime.timezone.utc)
    except (OSError, OverflowError, ValueError):
        return None
    return dt.strftime("%Y-%m-%dT%H:%M:%S.") + "{:03d}Z".format(dt.microsecond // 1000)


def _opencode_replies(path: Path, conversation_id: str,
                      include_prompts: bool = False,
                      messages: Optional[list] = None,
                      keyed: bool = False,
                      limit: int = -1):  # SQLite reads a negative LIMIT as none.
    import sqlite3
    from urllib.parse import quote

    try:
        resolved = path.expanduser().resolve(strict=True)
        info = resolved.stat()
    except OSError as error:
        raise ReplyError("OpenCode database is unavailable: {}".format(error))
    if resolved.suffix != ".db" or not stat.S_ISREG(info.st_mode):
        raise ReplyError("OpenCode database must be a regular .db file")
    if hasattr(os, "geteuid") and info.st_uid != os.geteuid():
        raise ReplyError("OpenCode database is not owned by this user")

    try:
        conn = sqlite3.connect("file:{}?mode=ro".format(quote(str(resolved), safe="/:")), uri=True, timeout=1.0)
    except sqlite3.Error as error:
        raise ReplyError("cannot open OpenCode database: {}".format(error))

    def _revert_message_id(raw_revert: Any) -> Optional[str]:
        if not isinstance(raw_revert, str) or not raw_revert.strip():
            return None
        try:
            parsed = json.loads(raw_revert)
        except json.JSONDecodeError:
            return None
        if isinstance(parsed, dict):
            mid = parsed.get("messageID")
            if isinstance(mid, str) and mid:
                return mid
        return None

    def _extract_visible_parts(items: List[Dict[str, Any]]) -> str:
        blocks = []
        for item in items:
            if not isinstance(item, dict) or item.get("type") != "text":
                continue
            if item.get("synthetic") is True or item.get("ignored") is True:
                continue
            text_val = item.get("text")
            if isinstance(text_val, str) and text_val.strip():
                normalized = text_val.replace("\r\n", "\n").replace("\r", "\n")
                cleaned = _clean_visible_text(normalized)
                if cleaned.strip():
                    blocks.append(cleaned)
        return "\n\n".join(blocks)

    try:
        tables = {
            row[0]
            for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
        }
        if "session_v2" in tables and "session_message" in tables:
            row = conn.execute(
                "SELECT id, revert FROM session_v2 WHERE id = ?",
                (conversation_id,),
            ).fetchone()
            if row is not None:
                revert_id = _revert_message_id(row[1])
                revert_seq = None
                if revert_id:
                    rev_row = conn.execute(
                        "SELECT seq FROM session_message WHERE session_id = ? AND id = ?",
                        (conversation_id, revert_id),
                    ).fetchone()
                    if rev_row is not None:
                        revert_seq = rev_row[0]
                if revert_seq is not None:
                    msg_rows = conn.execute(
                        "SELECT id, type, seq, time_created, data FROM session_message "
                        "WHERE session_id = ? AND type IN ('user', 'assistant') AND seq < ? "
                        "ORDER BY seq DESC, time_created DESC, id DESC LIMIT ?",
                        (conversation_id, revert_seq, limit),
                    ).fetchall()
                else:
                    msg_rows = conn.execute(
                        "SELECT id, type, seq, time_created, data FROM session_message "
                        "WHERE session_id = ? AND type IN ('user', 'assistant') "
                        "ORDER BY seq DESC, time_created DESC, id DESC LIMIT ?",
                        (conversation_id, limit),
                    ).fetchall()
                msg_rows.reverse()

                parts_by_msg: Dict[str, List[Dict[str, Any]]] = {}
                assistant_ids = [r[0] for r in msg_rows if r[1] == "assistant"]
                if assistant_ids and "session_part" in tables:
                    for offset in range(0, len(assistant_ids), 500):
                        chunk = assistant_ids[offset:offset + 500]
                        placeholders = ",".join("?" for _ in chunk)
                        part_rows = conn.execute(
                            "SELECT message_id, type, data FROM session_part "
                            "WHERE session_id = ? AND message_id IN ({}) "
                            "ORDER BY message_id, ordinal ASC".format(placeholders),
                            [conversation_id, *chunk],
                        ).fetchall()
                        for mid, ptype, pdata in part_rows:
                            parts_by_msg.setdefault(mid, [])
                            if ptype != "text" or not isinstance(pdata, str):
                                continue
                            try:
                                parsed_part = json.loads(pdata)
                            except json.JSONDecodeError:
                                continue
                            if isinstance(parsed_part, dict):
                                parts_by_msg[mid].append(parsed_part)

                replies_with_order = []
                last_prompt = None
                for order, (mid, mtype, _seq, time_created, raw_data) in enumerate(msg_rows):
                    try:
                        mdata = json.loads(raw_data) if isinstance(raw_data, str) else {}
                    except json.JSONDecodeError:
                        mdata = {}
                    if not isinstance(mdata, dict):
                        mdata = {}
                    if mtype == "user":
                        if include_prompts or messages is not None:
                            typed = _typed_message_text("opencode", mdata.get("text"))
                            if include_prompts:
                                last_prompt = _clean_prompt_snippet(typed) if typed else None
                            if typed:
                                _record_message(messages, mid, _ms_to_iso(time_created), typed, order)
                        continue
                    if mid in parts_by_msg:
                        text = _extract_visible_parts(parts_by_msg[mid])
                    else:
                        inline_content = mdata.get("content")
                        text = _extract_visible_parts(inline_content) if isinstance(inline_content, list) else ""
                    if not text.strip():
                        continue
                    timestamp = _ms_to_iso(time_created)
                    item = _make_reply(mid, timestamp, text, order)
                    if include_prompts and last_prompt:
                        item[2]["prompt"] = last_prompt
                    replies_with_order.append(item)
                replies_with_order.sort(key=lambda item: (item[0], item[1]))
                return replies_with_order if keyed else [reply for _, _, reply in replies_with_order]

        if "session" in tables and "message" in tables and "part" in tables:
            row = conn.execute(
                "SELECT id, revert FROM session WHERE id = ?",
                (conversation_id,),
            ).fetchone()
            if row is not None:
                revert_id = _revert_message_id(row[1])
                revert_boundary = None
                if revert_id:
                    rev_row = conn.execute(
                        "SELECT time_created, id FROM message WHERE session_id = ? AND id = ?",
                        (conversation_id, revert_id),
                    ).fetchone()
                    if rev_row is not None:
                        revert_boundary = (rev_row[0], rev_row[1])
                if revert_boundary is not None:
                    msg_rows = conn.execute(
                        "SELECT id, time_created, data FROM message "
                        "WHERE session_id = ? AND (time_created < ? OR (time_created = ? AND id < ?)) "
                        "ORDER BY time_created DESC, id DESC LIMIT ?",
                        (conversation_id, revert_boundary[0], revert_boundary[0], revert_boundary[1], limit),
                    ).fetchall()
                else:
                    msg_rows = conn.execute(
                        "SELECT id, time_created, data FROM message "
                        "WHERE session_id = ? ORDER BY time_created DESC, id DESC LIMIT ?",
                        (conversation_id, limit),
                    ).fetchall()
                msg_rows.reverse()

                parts_by_msg: Dict[str, List[Dict[str, Any]]] = {}
                kept_ids = [r[0] for r in msg_rows]
                if kept_ids:
                    for offset in range(0, len(kept_ids), 500):
                        chunk = kept_ids[offset:offset + 500]
                        placeholders = ",".join("?" for _ in chunk)
                        part_rows = conn.execute(
                            "SELECT message_id, data FROM part "
                            "WHERE session_id = ? AND message_id IN ({}) "
                            "ORDER BY time_created ASC, id ASC".format(placeholders),
                            [conversation_id, *chunk],
                        ).fetchall()
                        for mid, pdata in part_rows:
                            if not isinstance(pdata, str):
                                continue
                            try:
                                parsed_part = json.loads(pdata)
                            except json.JSONDecodeError:
                                continue
                            if isinstance(parsed_part, dict) and parsed_part.get("type") == "text":
                                parts_by_msg.setdefault(mid, []).append(parsed_part)

                replies_with_order = []
                last_prompt = None
                for order, (mid, time_created, raw_data) in enumerate(msg_rows):
                    try:
                        mdata = json.loads(raw_data) if isinstance(raw_data, str) else {}
                    except json.JSONDecodeError:
                        mdata = {}
                    role = mdata.get("role") if isinstance(mdata, dict) else None
                    if role == "user":
                        if include_prompts or messages is not None:
                            user_text = _extract_visible_parts(parts_by_msg.get(mid, []))
                            typed = _typed_message_text("opencode", user_text)
                            if include_prompts:
                                last_prompt = _clean_prompt_snippet(typed) if typed else None
                            if typed:
                                _record_message(messages, mid, _ms_to_iso(time_created), typed, order)
                        continue
                    if role != "assistant":
                        continue
                    text = _extract_visible_parts(parts_by_msg.get(mid, []))
                    if not text.strip():
                        continue
                    timestamp = _ms_to_iso(time_created)
                    item = _make_reply(mid, timestamp, text, order)
                    if include_prompts and last_prompt:
                        item[2]["prompt"] = last_prompt
                    replies_with_order.append(item)
                replies_with_order.sort(key=lambda item: (item[0], item[1]))
                return replies_with_order if keyed else [reply for _, _, reply in replies_with_order]

        raise ReplyError("OpenCode session {} not found in database".format(conversation_id))
    except sqlite3.Error as error:
        raise ReplyError("cannot read OpenCode session {}: {}".format(conversation_id, error))
    finally:
        conn.close()


def _read_transcript(agent: str, transcript_path: str, conversation_id: str, scope: str,
                     include_prompts: bool = False, collect: bool = False, keyed: bool = False):
    """Return (replies, typed messages, whether older records were left out).

    Scope "replies" reads the narrowest window that holds REPLIES_COUNT replies, "messages"
    the narrowest that holds MESSAGES_COUNT typed messages, and "check" the narrowest that
    proves the conversation. Any window may prove it on its own: a narrow one can cut off a
    needed parent, and a wide one can include an old rewind. So a refused window gives way
    to the next one.
    """
    if agent not in ("claude", "codex", "agy", "opencode"):
        raise ReplyError("unsupported agent: " + agent)
    path = Path(transcript_path)
    options = {"include_prompts": include_prompts, "keyed": keyed}
    if agent == "opencode":
        for limit in (MAX_TRANSCRIPT_ENTRIES, -1):
            found = [] if collect else None
            result = _opencode_replies(path, conversation_id, messages=found, limit=limit, **options)
            if scope != "messages" or len(found) >= MESSAGES_COUNT:
                break
        return result, found, False
    windows = [(MAX_TRANSCRIPT_BYTES, MAX_TRANSCRIPT_ENTRIES), (LONG_TRANSCRIPT_BYTES, LONG_TRANSCRIPT_ENTRIES),
               (WIDEST_TRANSCRIPT_BYTES, None)]
    enough = {"replies": REPLIES_COUNT, "messages": MESSAGES_COUNT}.get(scope, 0)
    best = first_error = None
    for window in windows:
        found = [] if collect else None
        try:
            entries, truncated = _read_entries(transcript_path, agent, *window)
            if agent == "claude":
                result = _claude_replies(path, conversation_id, entries, truncated, messages=found, **options)
            elif agent == "agy":
                result = _agy_replies(conversation_id, entries, messages=found, **options)
            else:
                result = _codex_replies(conversation_id, entries, messages=found, **options)
        except ReplyError as error:
            first_error = first_error or error
            continue
        best = (result, found, truncated)
        if len(found if scope == "messages" else result) >= enough or not truncated:
            break
    if best is None:
        raise first_error
    return best


def _parse_transcript(agent: str, transcript_path: str, conversation_id: str,
                      include_prompts: bool = False, scope: str = "replies"):
    return _read_transcript(agent, transcript_path, conversation_id, scope, include_prompts)[0]


# Reads that main() started while it still checks which conversation the pane shows.
_started_reads: Dict[Tuple[str, str, str], Callable[[], Any]] = {}


def _check_transcript(agent: str, transcript_path: str, conversation_id: str) -> None:
    """Prove that the transcript holds this conversation. A read already under way proves it too."""
    started = _started_reads.get((agent, transcript_path, conversation_id))
    if started:
        started()
    else:
        _parse_transcript(agent, transcript_path, conversation_id, scope="check")


def read_conversation(agent: str, transcript_path: str, conversation_id: str, include_prompts: bool = False):
    """Return (replies, typed messages, last message position) for the reply list."""
    return _read_conversation(agent, transcript_path, conversation_id, "replies", include_prompts)[:3]


def _read_conversation(agent: str, transcript_path: str, conversation_id: str, scope: str,
                       include_prompts: bool = False):
    """Return (replies, typed messages, last message position, truncated), each oldest first.

    lastMessage.afterReplies counts replies that sort before the newest typed
    message, using the same key as the reply list, so the picker can draw a
    divider exactly at that boundary.
    """
    keyed, collected, truncated = _read_transcript(agent, transcript_path, conversation_id, scope,
                                                   include_prompts, collect=True, keyed=True)
    if any(key is None for key, _, _ in collected):
        # A message with an unknown time sorts right after the entry before it in the transcript.
        known = sorted((order, key) for key, order, _ in keyed + collected if key is not None)
        earliest = _datetime.datetime.min.replace(tzinfo=_datetime.timezone.utc)
        collected = [(key if key is not None else max((k for o, k in known if o < order), default=earliest),
                      order, message) for key, order, message in collected]
    collected.sort(key=lambda item: (item[0], item[1]))
    last = None
    if collected:
        key, order, newest = collected[-1]
        after = sum(1 for reply_key, reply_order, _ in keyed if (reply_key, reply_order) < (key, order))
        last = {"id": newest["id"], "timestamp": newest["timestamp"], "afterReplies": after}
    return [reply for _, _, reply in keyed], [message for _, _, message in collected], last, truncated


def register_binding(
    agent: str,
    pid: int,
    rex_session: str,
    rex_block: str,
    conversation_id: str,
    transcript_path: str,
    allow_pending: bool = False,
    native_child_pid: Optional[int] = None,
) -> Dict[str, Any]:
    if agent not in ("codex", "claude", "agy", "opencode"):
        raise ReplyError("agent must be codex, claude, agy, or opencode")
    rex_session = _require_token(rex_session, "Rex session id")
    rex_block = _require_token(rex_block, "Rex block id")
    conversation_id = _require_token(conversation_id, "conversation id")
    transcript_path = _require_token(transcript_path, "transcript path", 4096)
    expected_suffix = ".db" if agent == "opencode" else ".jsonl"
    source = Path(transcript_path).expanduser()
    if not source.is_absolute():
        raise ReplyError("transcript path must be absolute")
    pending = False
    try:
        source = source.resolve(strict=True)
        info = source.stat()
    except FileNotFoundError as error:
        if not allow_pending or source.suffix != expected_suffix:
            raise ReplyError("transcript path is unavailable: {}".format(error))
        source, info, pending = source.resolve(strict=False), None, True
    except OSError as error:
        raise ReplyError("transcript path is unavailable: {}".format(error))
    if source.suffix != expected_suffix or (info is not None and not stat.S_ISREG(info.st_mode)):
        raise ReplyError("transcript path must identify a regular {} file".format(expected_suffix))
    if info is not None and hasattr(os, "geteuid") and info.st_uid != os.geteuid():
        raise ReplyError("transcript is not owned by this user")

    start_identity = _process_start_identity(pid)
    child_start_identity = None
    if native_child_pid is not None:
        if isinstance(native_child_pid, bool) or not isinstance(native_child_pid, int) or native_child_pid <= 0:
            raise ReplyError("native child PID must be a positive integer")
        child_start_identity = _process_start_identity(native_child_pid)
    directory = _state_directory()
    path = _binding_path(directory, pid, start_identity)
    record = {
        "version": BINDING_VERSION,
        "agent": agent,
        "pid": pid,
        "process_start": start_identity,
        "rex_session": rex_session,
        "rex_block": rex_block,
        "conversation_id": conversation_id,
        "transcript_path": str(source),
        "pending": pending,
        "registered_at": _datetime.datetime.now(_datetime.timezone.utc).isoformat(),
    }
    if native_child_pid is not None:
        record["native_child_pid"] = native_child_pid
        record["native_child_start"] = child_start_identity
    _atomic_write(path, record)
    return record


def _validate_native_child(record: Dict[str, Any]) -> None:
    if "native_child_pid" not in record and "native_child_start" not in record:
        return
    child_pid = record.get("native_child_pid")
    child_start = record.get("native_child_start")
    if isinstance(child_pid, bool) or not isinstance(child_pid, int) or child_pid <= 0 or not isinstance(child_start, str) or not child_start:
        raise ReplyError("native child binding metadata is malformed")
    try:
        current_child_start = _process_start_identity(child_pid)
    except ReplyError as error:
        raise ReplyError("native child process changed or exited: {}".format(error))
    if current_child_start != child_start:
        raise ReplyError("native child process changed or exited")


def _pane_moved(pid: int, rex_session: str, rex_block: str, record: Dict[str, Any]) -> bool:
    """Whether Rex now shows this bound process and pane in `rex_session`.

    A pane keeps its ID when its tab moves to another session. The record stays as the
    hook wrote it, so that a concurrent hook is never overwritten.
    """
    import native_scope

    if record.get("rex_block") != rex_block:
        return False
    try:
        # Rex finds a pane only in the session that holds it.
        process = native_scope._run_rex_process(rex_session, rex_block)
    except native_scope.ReplyTimeout:
        raise
    except ReplyError:
        return False
    return native_scope._foreground_pid(process) == pid


def _current_binding(pid: int, agent: str, rex_session: str, rex_block: str) -> Tuple[Path, Dict[str, Any]]:
    start_identity = _process_start_identity(pid)
    path = _binding_path(_state_directory(), pid, start_identity)
    record = _read_binding(path)
    expected = {
        "agent": agent,
        "pid": pid,
        "process_start": start_identity,
        "rex_session": rex_session,
        "rex_block": rex_block,
    }
    for key, value in expected.items():
        if record.get(key) != value and not (key == "rex_session" and _pane_moved(pid, rex_session, rex_block, record)):
            raise ReplyError("active reply binding does not match {}".format(key))
    _validate_native_child(record)
    _require_token(record.get("conversation_id"), "bound conversation id")
    _require_token(record.get("transcript_path"), "bound transcript path", 4096)
    return path, record


def _recover_codex_binding(pid: int, rex_session: str, rex_block: str) -> Tuple[Path, Dict[str, Any]]:
    """Bind only the single rollout open by this pane's exact foreground Codex PID."""
    import uuid
    import native_scope

    process = native_scope._run_rex_process(rex_session, rex_block)
    if native_scope._recognized_agent(process) != "codex" or native_scope._foreground_pid(process) != pid:
        raise ReplyError("Rex foreground Codex process changed; refusing transcript recovery")
    info = native_scope._process_info(pid)
    start_identity = _process_start_identity(pid)
    if native_scope._agent_path(info.path) != "codex" or info.start_identity != start_identity:
        raise ReplyError("foreground Codex process identity changed; refusing transcript recovery")

    transcripts = native_scope._open_codex_rollouts(pid)
    from_daemon = False
    foreground_cwd = (process.get("foreground") or {}).get("cwd") if isinstance(process.get("foreground"), dict) else None
    if not transcripts:
        # Codex 0.174+ delegates thread persistence to a shared app-server-daemon,
        # so the TUI PID holds no rollout FDs directly.
        try:
            existing_path, existing_record = _current_binding(pid, "codex", rex_session, rex_block)
        except ReplyError as error:
            if not str(error).startswith("no active reply binding"):
                raise
        else:
            if Path(existing_record["transcript_path"]).is_file():
                _check_transcript("codex", existing_record["transcript_path"], existing_record["conversation_id"])
                return existing_path, existing_record
        daemon_transcripts = native_scope._open_codex_daemon_rollouts(foreground_cwd)
        if not daemon_transcripts:
            raise ReplyError("no Codex rollout is open by the foreground PID; start a turn and retry")
        if len(daemon_transcripts) != 1:
            raise ReplyError(
                "multiple Codex rollouts are open by the Codex daemon for this directory; "
                "refusing to guess"
            )
        transcripts = daemon_transcripts
        from_daemon = True
    if len(transcripts) != 1:
        raise ReplyError("multiple Codex rollouts are open by the foreground PID; refusing to guess")
    transcript = Path(transcripts[0]).resolve(strict=True)
    match = CODEX_ROLLOUT.fullmatch(transcript.name)
    parts = transcript.parts
    if not match or len(parts) < 5 or parts[-5] != "sessions" or tuple(parts[-4:-1]) != match.group(1, 2, 3):
        raise ReplyError("foreground Codex has an invalid rollout path; refusing transcript recovery")
    try:
        conversation_id = str(uuid.UUID(match.group(4)))
    except ValueError:
        raise ReplyError("foreground Codex rollout has an invalid thread id")
    _check_transcript("codex", str(transcript), conversation_id)

    if _process_start_identity(pid) != start_identity:
        raise ReplyError("foreground Codex session changed during transcript recovery")
    if from_daemon:
        if native_scope._open_codex_daemon_rollouts(foreground_cwd) != [str(transcript)]:
            raise ReplyError("foreground Codex daemon session changed during transcript recovery")
    elif native_scope._open_codex_rollouts(pid) != [str(transcript)]:
        raise ReplyError("foreground Codex session changed during transcript recovery")
    process = native_scope._run_rex_process(rex_session, rex_block)
    if native_scope._recognized_agent(process) != "codex" or native_scope._foreground_pid(process) != pid:
        raise ReplyError("Rex foreground Codex process changed during transcript recovery")
    existing = None
    try:
        existing_path, existing = _current_binding(pid, "codex", rex_session, rex_block)
    except ReplyError as error:
        if not str(error).startswith("no active reply binding"):
            raise
    if existing is not None:
        if existing.get("conversation_id") == conversation_id and existing.get("transcript_path") == str(transcript):
            return existing_path, existing
        raise ReplyError("Codex foreground thread changed without a matching lifecycle binding; refusing stale transcript")

    record = register_binding("codex", pid, rex_session, rex_block, conversation_id, str(transcript))
    binding_path = _binding_path(_state_directory(), pid, start_identity)
    current_path, current = _current_binding(pid, "codex", rex_session, rex_block)
    if current_path != binding_path or current != record or current.get("conversation_id") != conversation_id:
        raise ReplyError("Codex binding changed during transcript recovery")
    return current_path, current


def _recover_agy_binding(pid: int, rex_session: str, rex_block: str) -> Tuple[Path, Dict[str, Any]]:
    """Bind the active Antigravity conversation open by this pane's exact foreground agy PID."""
    import native_scope

    process = native_scope._run_rex_process(rex_session, rex_block)
    if native_scope._recognized_agent(process) != "agy" or native_scope._foreground_pid(process) != pid:
        raise ReplyError("Rex foreground Antigravity process changed; refusing transcript recovery")
    info = native_scope._process_info(pid)
    start_identity = _process_start_identity(pid)
    if native_scope._agent_path(info.path) != "agy" or info.start_identity != start_identity:
        raise ReplyError("foreground Antigravity process identity changed; refusing transcript recovery")

    found = native_scope._open_agy_conversations(pid)
    candidates = found.get("presence") or found.get("db") or found.get("brain")
    if not candidates:
        raise ReplyError("no Antigravity transcript is open by the foreground PID; start a turn and retry")
    if len(candidates) != 1:
        raise ReplyError("multiple Antigravity conversations are open by the foreground PID; refusing to guess")

    conversation_id, transcript_str = candidates[0]
    if not transcript_str:
        raise ReplyError("no Antigravity transcript is open by the foreground PID; start a turn and retry")
    transcript = Path(transcript_str).resolve(strict=True)
    _check_transcript("agy", str(transcript), conversation_id)

    if _process_start_identity(pid) != start_identity:
        raise ReplyError("foreground Antigravity process changed during transcript recovery")
    refreshed = native_scope._open_agy_conversations(pid)
    refreshed_candidates = refreshed.get("presence") or refreshed.get("db") or refreshed.get("brain")
    if refreshed_candidates != [(conversation_id, str(transcript))]:
        raise ReplyError("foreground Antigravity conversation changed during transcript recovery")
    process = native_scope._run_rex_process(rex_session, rex_block)
    if native_scope._recognized_agent(process) != "agy" or native_scope._foreground_pid(process) != pid:
        raise ReplyError("Rex foreground Antigravity process changed during transcript recovery")

    record = register_binding("agy", pid, rex_session, rex_block, conversation_id, str(transcript))
    binding_path = _binding_path(_state_directory(), pid, start_identity)
    current_path, current = _current_binding(pid, "agy", rex_session, rex_block)
    if current_path != binding_path or current != record or current.get("conversation_id") != conversation_id:
        raise ReplyError("Antigravity binding changed during transcript recovery")
    return current_path, current


def _recover_opencode_binding(pid: int, rex_session: str, rex_block: str) -> Tuple[Path, Dict[str, Any]]:
    """Bind the active OpenCode session open by this pane's exact foreground opencode PID."""
    import native_scope

    ask_title = native_scope._run_rex_title
    pane_title = in_background(lambda: ask_title(rex_session, rex_block))
    process = native_scope._run_rex_process(rex_session, rex_block)
    if native_scope._recognized_agent(process) != "opencode" or native_scope._foreground_pid(process) != pid:
        raise ReplyError("Rex foreground OpenCode process changed; refusing transcript recovery")
    info = native_scope._process_info(pid)
    start_identity = _process_start_identity(pid)
    if native_scope._agent_path(info.path) != "opencode" or info.start_identity != start_identity:
        raise ReplyError("foreground OpenCode process identity changed; refusing transcript recovery")

    foreground = process.get("foreground") if isinstance(process.get("foreground"), dict) else {}
    foreground_cwd = foreground.get("cwd") if isinstance(foreground.get("cwd"), str) else None
    conversation_id, db_path = native_scope._resolve_opencode_session(pid, rex_session, rex_block, foreground_cwd,
                                                                      pane_title)
    db_resolved = Path(db_path).resolve(strict=True)
    _check_transcript("opencode", str(db_resolved), conversation_id)

    if _process_start_identity(pid) != start_identity:
        raise ReplyError("foreground OpenCode process changed during transcript recovery")
    ask_process = native_scope._run_rex_process
    pane_process = in_background(lambda: ask_process(rex_session, rex_block))
    rechecked_id, rechecked_db = native_scope._resolve_opencode_session(pid, rex_session, rex_block, foreground_cwd)
    if rechecked_id != conversation_id or Path(rechecked_db).resolve(strict=True) != db_resolved:
        raise ReplyError("foreground OpenCode session changed during transcript recovery")
    process = pane_process()
    if native_scope._recognized_agent(process) != "opencode" or native_scope._foreground_pid(process) != pid:
        raise ReplyError("Rex foreground OpenCode process changed during transcript recovery")

    record = register_binding("opencode", pid, rex_session, rex_block, conversation_id, str(db_resolved))
    binding_path = _binding_path(_state_directory(), pid, start_identity)
    current_path, current = _current_binding(pid, "opencode", rex_session, rex_block)
    if current_path != binding_path or current != record or current.get("conversation_id") != conversation_id:
        raise ReplyError("OpenCode binding changed during transcript recovery")
    return current_path, current


def _list_claude_sessions(pid: int, claude_pid: Optional[int] = None):
    """Ask the pane's Claude for its running sessions, and do not wait for the answer.

    Return (executable, finish), or None. `claude_pid` is the Claude process that CUX runs.
    """
    import claude_background
    import native_scope

    try:
        path = native_scope._process_info(pid).path
        if native_scope._clean_executable_name(path) == "cux" and claude_pid:
            path = native_scope._process_info(claude_pid).path
    except (ReplyError, OSError):
        return None
    if native_scope._agent_path(path) != "claude":
        return None
    ask = claude_background._running_sessions
    return path, in_background(lambda: ask(path))


def _claude_background_binding(pid: int, rex_session: str, rex_block: str,
                               listing: Optional[Tuple[str, Callable[[], Any]]] = None) -> Optional[Dict[str, Any]]:
    """Bind the pane to the Claude background session it shows, or return None.

    The record is never written: Claude's hooks for that session run in its daemon,
    outside this pane, so every read and validation looks the session up again.
    `listing` is a _list_claude_sessions() request already under way.
    """
    import claude_background
    import native_scope

    try:
        info = native_scope._process_info(pid)
    except (ReplyError, OSError):
        return None
    start_identity = _process_start_identity(pid)
    pane_title = None
    try:
        if native_scope._clean_executable_name(info.path) == "cux":
            # CUX owns the pane and its title; the Claude process it runs lists the sessions.
            # Finding that process takes a while, so ask Rex for the title meanwhile.
            ask_title = claude_background._pane_title
            pane_title = in_background(lambda: ask_title(rex_session, rex_block))
            info = native_scope.cux_claude_child(pid)
        if info is None or native_scope._agent_path(info.path) != "claude":
            return None
        shown = claude_background.shown_session(pid, info.path, rex_session, rex_block, info.pid,
                                                pane_title, listing[1] if listing and listing[0] == info.path else None)
    except ReplyTimeout:
        # The pane's own session may be an old one, so do not fall back to it.
        raise ReplyTimeout("could not check in time which Claude session this pane shows; close this view and try again")
    if shown is None:
        return None
    transcript, pending = claude_background.transcript_path(shown.get("sessionId"), shown.get("cwd"))
    return {
        "version": BINDING_VERSION,
        "agent": "claude",
        "pid": pid,
        "process_start": start_identity,
        "rex_session": rex_session,
        "rex_block": rex_block,
        "conversation_id": shown["sessionId"],
        "transcript_path": transcript,
        "pending": pending,
        "background_pid": shown.get("pid"),
    }


def _current_or_recover_binding(pid: int, agent: str, rex_session: str, rex_block: str,
                                allow_refresh: bool = False, listing=None) -> Tuple[Optional[Path], Dict[str, Any]]:
    if agent == "opencode":
        return _recover_opencode_binding(pid, rex_session, rex_block)
    if agent == "claude":
        background = _claude_background_binding(pid, rex_session, rex_block, listing)
        if background is not None:
            return None, background
        return _current_binding(pid, agent, rex_session, rex_block)
    if agent == "agy":
        if allow_refresh:
            try:
                return _recover_agy_binding(pid, rex_session, rex_block)
            except ReplyError as error:
                if not str(error).startswith("no Antigravity transcript is open"):
                    raise
                return _current_binding(pid, agent, rex_session, rex_block)
        try:
            binding_path, record = _current_binding(pid, agent, rex_session, rex_block)
        except ReplyError as error:
            if not str(error).startswith("no active reply binding"):
                raise
            return _recover_agy_binding(pid, rex_session, rex_block)
        else:
            if Path(record["transcript_path"]).exists() or record.get("pending") is True:
                return binding_path, record
            return _recover_agy_binding(pid, rex_session, rex_block)
    if agent != "codex":
        return _current_binding(pid, agent, rex_session, rex_block)
    try:
        binding_path, record = _current_binding(pid, agent, rex_session, rex_block)
    except ReplyError as error:
        if not str(error).startswith("no active reply binding"):
            raise
    else:
        if record.get("pending") is True and not Path(record["transcript_path"]).exists():
            return binding_path, record
    return _recover_codex_binding(pid, rex_session, rex_block)


def _ensure_binding_unchanged(path: Optional[Path], pid: int, record: Dict[str, Any], current=None) -> None:
    """`current` returns the result of a _claude_background_binding() check already under way."""
    if path is None:
        current = current() if current else _claude_background_binding(pid, record["rex_session"], record["rex_block"])
        if current is None or any(current.get(key) != record.get(key) for key in
                                  ("process_start", "conversation_id", "transcript_path", "background_pid")):
            raise ReplyError("Claude background session changed during validation")
        return
    _validate_native_child(record)
    start_identity = _process_start_identity(pid)
    if start_identity != record.get("process_start"):
        raise ReplyError("foreground process changed during validation")
    current_path = _binding_path(_state_directory(), pid, start_identity)
    if current_path != path or _read_binding(current_path) != record:
        raise ReplyError("active session changed during validation")


def _check_background_again(path: Optional[Path], pid: int, record: Dict[str, Any]) -> Optional[Callable[[], Any]]:
    """Start the last check of a Claude background session, which takes longer than reading it."""
    if path is not None:
        return None
    check = _claude_background_binding
    listing = _list_claude_sessions(pid)
    return in_background(lambda: check(pid, record["rex_session"], record["rex_block"], listing))


def _verified_binding(
    agent: str,
    pid: int,
    rex_session: str,
    rex_block: str,
    conversation_id: Optional[str] = None,
    listing=None,
) -> Dict[str, Any]:
    background = _claude_background_binding(pid, rex_session, rex_block, listing) if agent == "claude" else None
    if background is not None:
        path, record = None, background
    else:
        path, record = _current_binding(pid, agent, rex_session, rex_block)
    if conversation_id is not None and record.get("conversation_id") != conversation_id:
        raise ReplyError("bound conversation id changed")
    # Reading and validating the exact source is part of validation: an old binding
    # cannot survive transcript replacement, truncation, or a different native session.
    current = _check_background_again(path, pid, record)
    _check_transcript(agent, record["transcript_path"], record["conversation_id"])
    _ensure_binding_unchanged(path, pid, record, current)
    return record


def unregister_binding(
    agent: str,
    pid: int,
    rex_session: str,
    rex_block: str,
    conversation_id: str,
    native_child_pid: Optional[int] = None,
) -> bool:
    start_identity = _process_start_identity(pid)
    path = _binding_path(_state_directory(), pid, start_identity)
    try:
        record = _read_binding(path)
    except ReplyError as error:
        if str(error).startswith("no active reply binding"):
            return False
        raise
    expected = (agent, pid, start_identity, rex_session, rex_block, conversation_id)
    actual = (
        record.get("agent"),
        record.get("pid"),
        record.get("process_start"),
        record.get("rex_session"),
        record.get("rex_block"),
        record.get("conversation_id"),
    )
    if actual != expected:
        return False
    if native_child_pid is not None:
        try:
            _validate_native_child(record)
        except ReplyError:
            return False
        if record.get("native_child_pid") != native_child_pid:
            return False
    try:
        path.unlink()
    except FileNotFoundError:
        return False
    return True


def invalidate_binding(agent: str, pid: int, rex_session: str, rex_block: str) -> bool:
    """A native SessionStart must retire old state even if the new path is absent."""
    try:
        _, record = _current_binding(pid, agent, rex_session, rex_block)
    except ReplyError as error:
        # A dead CUX child is already unusable; the next registration replaces
        # its owned record. Never require the exited child to validate a resume.
        if str(error).startswith(("no active reply binding", "native child process changed or exited")):
            return False
        raise
    # The record names the pane's old session when its tab has moved.
    return unregister_binding(agent, pid, record["rex_session"], rex_block, record["conversation_id"])


def _codex_thread_id_matches(name: str, thread_id: str) -> bool:
    # Current Codex rollouts are date-partitioned JSONL files whose canonical
    # basename carries the thread id; reverted rollouts append a second UUID.
    match = CODEX_ROLLOUT.fullmatch(name)
    return bool(match and match.group(4).lower() == thread_id.lower())


def find_codex_transcript(thread_id: str, codex_home: Optional[str] = None) -> str:
    thread_id = _require_token(thread_id, "CODEX_THREAD_ID", 128)
    try:
        import uuid

        thread_id = str(uuid.UUID(thread_id))
    except (ValueError, AttributeError):
        raise ReplyError("CODEX_THREAD_ID must be a Codex UUID")
    home = Path(codex_home).expanduser() if codex_home else Path(os.environ.get("CODEX_HOME", Path.home() / ".codex")).expanduser()
    sessions = home / "sessions"
    if not sessions.is_dir() or sessions.is_symlink():
        raise ReplyError("Codex sessions directory is unavailable; enable the Rex Codex hook for an exact transcript path")
    matches = []
    try:
        for root, dirs, files in os.walk(str(sessions), followlinks=False):
            dirs[:] = [directory for directory in dirs if not (Path(root) / directory).is_symlink()]
            for filename in files:
                if _codex_thread_id_matches(filename, thread_id):
                    candidate = Path(root) / filename
                    if candidate.is_file() and not candidate.is_symlink():
                        matches.append(candidate.resolve(strict=True))
    except OSError as error:
        raise ReplyError("cannot locate exact Codex thread transcript: {}".format(error))
    unique = sorted(set(matches))
    if not unique:
        raise ReplyError(
            "no JSONL rollout filename matches CODEX_THREAD_ID {}; enable the Rex Codex SessionStart hook to supply its exact transcript path".format(thread_id)
        )
    if len(unique) != 1:
        raise ReplyError(
            "multiple Codex rollouts match this thread; refusing to guess the active branch. Enable the Rex Codex SessionStart hook for an exact transcript path"
        )
    return str(unique[0])


def _env_token(name: str) -> str:
    return _require_token(os.environ.get(name), name)


def in_background(work: Callable[[], Any]) -> Callable[[], Any]:
    """Start work() in a thread. The returned function waits for its result, or raises its error."""
    outcome: Dict[str, Any] = {}

    def run() -> None:
        try:
            outcome["result"] = work()
        except BaseException as error:
            outcome["error"] = error

    thread = threading.Thread(target=run, daemon=True)
    thread.start()

    def finish() -> Any:
        thread.join()
        if "error" in outcome:
            raise outcome["error"]
        return outcome["result"]

    return finish


def _read_ahead(agent: str, pid: int, rex_session: str, rex_block: str, scope: str, include_prompts: bool):
    """Start what the pane's last known binding says is needed, while the slower checks run.

    The checks run as usual, and use a result only if they name the same conversation.
    Return a _list_claude_sessions() request, or None.
    """
    try:
        record = _current_binding(pid, agent, rex_session, rex_block)[1]
        path, conversation = record["transcript_path"], record["conversation_id"]
        readable = Path(path).exists()
    except (ReplyError, OSError, ValueError, TypeError):
        return None  # The checks report it.
    listing = _list_claude_sessions(pid, record.get("native_child_pid")) if agent == "claude" else None
    if readable:
        _started_reads[(agent, path, conversation)] = in_background(
            lambda: _read_conversation(agent, path, conversation, scope, include_prompts=include_prompts))
    return listing


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Read oldest-first Rex assistant replies from an exact Codex, Claude, Antigravity, or OpenCode session.")
    subparsers = parser.add_subparsers(dest="command", required=True)
    for command in ("replies", "messages", "validate"):
        sub = subparsers.add_parser(command)
        sub.add_argument("--agent", choices=("codex", "claude", "agy", "opencode"), required=True)
        sub.add_argument("--pid", type=int, required=True)
        sub.add_argument("--session", required=True, dest="rex_session")
        sub.add_argument("--block", required=True, dest="rex_block")
        if command == "validate":
            sub.add_argument("--conversation", required=True, dest="conversation_id")
        elif command == "replies":
            sub.add_argument("--include-prompts", action="store_true", dest="include_prompts")
    register = subparsers.add_parser("register")
    register.add_argument("--agent", choices=("codex", "claude", "agy", "opencode"), required=True)
    register.add_argument("--pid", type=int, required=True)
    register.add_argument("--session", required=True, dest="rex_session")
    register.add_argument("--block", required=True, dest="rex_block")
    register.add_argument("--conversation", required=True, dest="conversation_id")
    register.add_argument("--transcript", required=True, dest="transcript_path")
    unregister = subparsers.add_parser("unregister")
    unregister.add_argument("--agent", choices=("codex", "claude", "agy", "opencode"), required=True)
    unregister.add_argument("--pid", type=int, required=True)
    unregister.add_argument("--session", required=True, dest="rex_session")
    unregister.add_argument("--block", required=True, dest="rex_block")
    unregister.add_argument("--conversation", required=True, dest="conversation_id")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    args = _parser().parse_args(argv)
    _started_reads.clear()
    try:
        if args.command == "register":
            record = register_binding(
                args.agent,
                args.pid,
                args.rex_session,
                args.rex_block,
                args.conversation_id,
                args.transcript_path,
            )
            print(json.dumps({"registered": True, "sessionId": record["conversation_id"]}, separators=(",", ":")))
            return 0
        if args.command == "unregister":
            removed = unregister_binding(
                args.agent,
                args.pid,
                args.rex_session,
                args.rex_block,
                args.conversation_id,
            )
            print(json.dumps({"unregistered": removed}, separators=(",", ":")))
            return 0
        if args.command == "validate":
            listing = _read_ahead(args.agent, args.pid, args.rex_session, args.rex_block, "check", False)
            if args.agent != "claude":  # _verified_binding() makes the same check for Claude.
                _current_or_recover_binding(args.pid, args.agent, args.rex_session, args.rex_block)
            record = _verified_binding(
                args.agent,
                args.pid,
                args.rex_session,
                args.rex_block,
                args.conversation_id,
                listing,
            )
            print(json.dumps({"valid": True, "sessionId": record["conversation_id"]}, separators=(",", ":")))
            return 0
        include_prompts = getattr(args, "include_prompts", False)
        listing = _read_ahead(args.agent, args.pid, args.rex_session, args.rex_block, args.command, include_prompts)
        binding_path, record = _current_or_recover_binding(args.pid, args.agent, args.rex_session, args.rex_block,
                                                           allow_refresh=True, listing=listing)
        current = _check_background_again(binding_path, args.pid, record)
        started = _started_reads.get((args.agent, record["transcript_path"], record["conversation_id"]))
        if record.get("pending") is True and not Path(record["transcript_path"]).exists():
            replies, messages, last, older = [], [], None, False  # New native sessions may not persist their file until the first turn.
        elif started:
            replies, messages, last, older = started()
        else:
            replies, messages, last, older = _read_conversation(
                args.agent,
                record["transcript_path"],
                record["conversation_id"],
                args.command,
                include_prompts=include_prompts,
            )
        _ensure_binding_unchanged(binding_path, args.pid, record, current)
        if args.command == "messages":
            kept, truncated = cap_messages(messages)
            payload = {"sessionId": record["conversation_id"], "messages": kept, "truncated": truncated or older}
        else:
            replies, last = cap_replies(replies, last)
            payload = {"sessionId": record["conversation_id"], "replies": replies}
            if last is not None:
                payload["lastMessage"] = last
        print(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))
        return 0
    except ReplyError as error:
        print("rex-annotation: {}".format(error), file=sys.stderr)
        if str(error).startswith("no active reply binding"):
            print("Run rex-annotation install, then start a normal codex, claude, or cux session in its Rex pane. Existing agent processes are not reloaded by setup.", file=sys.stderr)
        return 1
    except (OSError, ValueError, TypeError) as error:
        print("rex-annotation: failed safely: {}".format(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    # The helpers import this file by name. Share this copy, so main() catches their errors.
    sys.modules["session_replies"] = sys.modules["__main__"]
    sys.exit(main())
