#!/usr/bin/env python3
"""Resolve exact Rex foreground scope for native Codex and Claude hooks."""

import ctypes
import errno
import json
import os
import re
import select
import selectors
import shutil
import stat
import subprocess
import sys
import threading
import time
from collections import namedtuple
from typing import Any, Callable, Dict, List, Optional

from session_replies import ReplyError, ReplyTimeout, _require_token

MAX_REX_OUTPUT = 64 * 1024
MAX_OPEN_FILES_OUTPUT = 128 * 1024
REX_TIMEOUT_SECONDS = 1.6
REX_CLI_TIMEOUT_SECONDS = 1
OPEN_FILES_TIMEOUT_SECONDS = 1.5
MAX_ANCESTRY_DEPTH = 64
CODEX_ROLLOUT = re.compile(
    r"^rollout-(\d{4})-(\d{2})-(\d{2})T\d{2}-\d{2}-\d{2}-"
    r"([0-9a-fA-F-]{36})(?:_([0-9a-fA-F-]{36}))?\.jsonl$"
)

ProcessInfo = namedtuple("ProcessInfo", "pid parent_pid uid start_identity path", defaults=[""])
NativeScope = namedtuple("NativeScope", "rex_session rex_block pid native_child_pid", defaults=[None])


def _linux_process_info(pid: int) -> ProcessInfo:
    stat_path = "/proc/{}/stat".format(pid)
    try:
        with open(stat_path, "r", encoding="ascii") as process_stat:
            data = process_stat.read(8192)
        close = data.rfind(")")
        if close < 0:
            raise ReplyError("cannot identify process ancestry")
        fields = data[close + 2 :].split()
        if len(fields) <= 19 or fields[0] == "Z":
            raise ReplyError("process is no longer running")
        parent_pid = int(fields[1])
        start_time = fields[19]
        owner = os.stat("/proc/{}".format(pid)).st_uid
        with open(stat_path, "r", encoding="ascii") as process_stat:
            check = process_stat.read(8192)
        check_close = check.rfind(")")
        check_fields = check[check_close + 2 :].split() if check_close >= 0 else []
        if len(check_fields) <= 19 or check_fields[19] != start_time:
            raise ReplyError("process identity changed during ancestry check")
    except FileNotFoundError:
        raise ReplyError("process is no longer running")
    except (OSError, ValueError, IndexError) as error:
        if isinstance(error, ReplyError):
            raise
        raise ReplyError("cannot identify process ancestry: {}".format(error))
    if owner != os.geteuid() or parent_pid < 0:
        raise ReplyError("process owner or ancestry is not trusted")
    return ProcessInfo(pid, parent_pid, owner, "linux:{}".format(start_time), os.readlink("/proc/{}/exe".format(pid)))


def _darwin_process_info(pid: int) -> ProcessInfo:
    # PROC_PIDTBSDINFO is the public libproc interface; never run setuid /bin/ps.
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
        raise ReplyError("cannot identify process ancestry: {}".format(error))
    if size == 0 and error in (errno.ESRCH, errno.ENOENT):
        raise ReplyError("process is no longer running")
    if size != ctypes.sizeof(info):
        raise ReplyError("cannot identify process ancestry via libproc")
    if info.status == 5 or info.pid != pid or info.uid != os.geteuid() or not info.start_sec:
        raise ReplyError("process owner or identity is not trusted")
    if info.ppid < 0:
        raise ReplyError("cannot identify process ancestry")
    path_buffer = ctypes.create_string_buffer(4096)
    path_query = library.proc_pidpath
    path_query.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    path_query.restype = ctypes.c_int
    if path_query(pid, path_buffer, len(path_buffer)) > 0:
        path = os.fsdecode(path_buffer.value)
    else:
        # On macOS, proc_pidpath fails once a running binary is replaced/unlinked
        # in place (for example after an agy self-update). Fall back to BSD name/comm.
        fallback = info.name or info.comm
        if not fallback:
            raise ReplyError("cannot identify the process executable")
        path = os.fsdecode(fallback)
    return ProcessInfo(pid, info.ppid, info.uid,
                       "darwin:{}:{}".format(info.start_sec, info.start_usec),
                       path)


def _process_info(pid: int) -> ProcessInfo:
    if pid <= 0:
        raise ReplyError("PID must be a positive integer")
    if sys.platform.startswith("linux"):
        return _linux_process_info(pid)
    if sys.platform == "darwin":
        return _darwin_process_info(pid)
    raise ReplyError("process ancestry is unsupported on this platform")


def _darwin_open_files(pid: int) -> Optional[List[str]]:
    """Return the paths of the process's open files, or None when libproc cannot tell.

    This is where lsof gets them too, but starting lsof takes about 40 ms.
    """
    if sys.platform != "darwin":
        return None
    path_offset, info_size = 176, 1200  # struct vnode_fdinfowithpath in sys/proc_info.h; the path ends it.
    try:
        library = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        arguments = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
        library.proc_pidinfo.argtypes = arguments
        library.proc_pidinfo.restype = ctypes.c_int
        library.proc_pidfdinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
        library.proc_pidfdinfo.restype = ctypes.c_int
        room = library.proc_pidinfo(pid, 1, 0, None, 0)  # PROC_PIDLISTFDS: how many bytes the list may need.
        while 0 < room <= 8 * 65536:
            listed = (ctypes.c_uint32 * (room // 4))()  # Pairs of descriptor and type.
            used = library.proc_pidinfo(pid, 1, 0, listed, room)
            if used <= 0:
                return None
            if used < room:
                break
            room *= 2  # It was full, so it may be cut.
        else:
            return None
        names = []
        info = ctypes.create_string_buffer(info_size)
        for index in range(0, used // 4, 2):
            if listed[index + 1] != 1:  # PROX_FDTYPE_VNODE
                continue
            ctypes.set_errno(0)
            size = library.proc_pidfdinfo(pid, listed[index], 2, info, info_size)  # PROC_PIDFDVNODEPATHINFO
            if size == info_size:
                names.append(os.fsdecode(info.raw[path_offset:].split(b"\0", 1)[0]))
            elif ctypes.get_errno() not in (errno.EBADF, errno.ENOENT):  # Closed or deleted meanwhile.
                return None
        return names
    except (OSError, AttributeError):
        return None


def _open_codex_rollouts(pid: int):
    """Return only canonical rollout files open by this exact Codex process."""
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        raise ReplyError("Codex PID must be a positive integer")
    process = _process_info(pid)
    if _agent_path(process.path) != "codex":
        raise ReplyError("foreground process is not Codex")
    start_identity = process.start_identity
    names = []
    listed = _darwin_open_files(pid)

    if sys.platform.startswith("linux"):
        directory = "/proc/{}/fd".format(pid)
        try:
            descriptors = os.listdir(directory)
        except OSError as error:
            raise ReplyError("cannot inspect foreground Codex files: {}".format(error))
        if len(descriptors) > 8192:
            raise ReplyError("foreground Codex has too many open files to inspect safely")
        for descriptor in descriptors:
            try:
                names.append(os.readlink(os.path.join(directory, descriptor)))
            except FileNotFoundError:
                continue  # The descriptor closed during enumeration.
            except OSError as error:
                raise ReplyError("cannot inspect foreground Codex files: {}".format(error))
    elif listed is not None:
        names.extend(listed)
    elif sys.platform == "darwin":
        lsof = "/usr/sbin/lsof"
        try:
            executable = os.lstat(lsof)
        except OSError as error:
            raise ReplyError("macOS lsof is unavailable: {}".format(error))
        if (not stat.S_ISREG(executable.st_mode) or executable.st_uid != 0
                or executable.st_mode & (stat.S_ISUID | stat.S_ISGID | 0o022)):
            raise ReplyError("refusing an untrusted or set-ID lsof executable")
        try:
            process = subprocess.Popen([lsof, "-n", "-p", str(pid), "-Fn"], stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, close_fds=True)
        except OSError as error:
            raise ReplyError("cannot inspect foreground Codex files: {}".format(error))
        output = bytearray()
        selector = selectors.DefaultSelector()
        try:
            if process.stdout is None:
                raise ReplyError("lsof did not provide an output stream")
            selector.register(process.stdout, selectors.EVENT_READ)
            eof = False
            deadline = time.monotonic() + OPEN_FILES_TIMEOUT_SECONDS
            while not eof:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    raise ReplyError("foreground Codex file inspection timed out")
                chunk = os.read(process.stdout.fileno(), 8192)
                if not chunk:
                    eof = True
                    break
                output.extend(chunk)
                if len(output) > MAX_OPEN_FILES_OUTPUT:
                    raise ReplyError("foreground Codex file list is oversized")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ReplyError("foreground Codex file inspection timed out")
            try:
                code = process.wait(timeout=remaining)
            except subprocess.TimeoutExpired:
                raise ReplyError("foreground Codex file inspection timed out")
        finally:
            selector.close()
            if process.poll() is None:
                try:
                    process.kill()
                except OSError:
                    pass
                try:
                    process.wait(timeout=0.2)
                except subprocess.TimeoutExpired:
                    pass
            if process.stdout is not None:
                process.stdout.close()
        if code != 0:
            raise ReplyError("cannot inspect foreground Codex files (lsof exit {})".format(code))
        try:
            names.extend(line[1:] for line in os.fsdecode(bytes(output)).splitlines() if line.startswith("n"))
        except UnicodeError as error:
            raise ReplyError("foreground Codex file paths are malformed: {}".format(error))
    else:
        raise ReplyError("open Codex transcript inspection is unsupported on this platform")

    matches = set()
    for name in names:
        if name.endswith(" (deleted)") or not os.path.isabs(name):
            continue
        normalized = os.path.realpath(name)
        parts = normalized.split(os.sep)
        match = CODEX_ROLLOUT.fullmatch(os.path.basename(normalized))
        if not match or len(parts) < 5 or parts[-5] != "sessions":
            continue
        year, month, day = match.group(1, 2, 3)
        if tuple(parts[-4:-1]) != (year, month, day):
            continue
        try:
            import uuid
            uuid.UUID(match.group(4))
            info = os.stat(normalized)
        except (OSError, ValueError):
            continue
        if stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid():
            matches.add(normalized)

    current = _process_info(pid)
    if current.start_identity != start_identity or _agent_path(current.path) != "codex":
        raise ReplyError("foreground Codex process changed during file inspection")
    return sorted(matches)


def _codex_home() -> str:
    return os.path.expanduser(os.environ.get("CODEX_HOME") or os.path.join(os.path.expanduser("~"), ".codex"))


def _codex_daemon_pid() -> Optional[int]:
    """Return the live user-owned Codex app-server-daemon PID when Codex 0.174+ uses one."""
    pid_file = os.path.join(_codex_home(), "app-server-daemon", "daemon.pid")
    try:
        info_stat = os.lstat(pid_file)
        if not stat.S_ISREG(info_stat.st_mode) or info_stat.st_uid != os.geteuid():
            return None
        with open(pid_file, "r", encoding="utf-8") as stream:
            data = json.loads(stream.read(8192))
    except (OSError, UnicodeError, json.JSONDecodeError):
        return None
    pid = data.get("pid") if isinstance(data, dict) else None
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        return None
    try:
        proc = _process_info(pid)
    except (ReplyError, OSError):
        return None
    if _agent_path(proc.path) != "codex":
        return None
    identity = data.get("processIdentity") if isinstance(data, dict) else None
    if sys.platform == "darwin" and isinstance(identity, dict):
        start_sec = identity.get("startSeconds")
        if isinstance(start_sec, int) and not proc.start_identity.startswith("darwin:{}:".format(start_sec)):
            return None
    return pid


def _is_codex_daemon_ancestor(hook_pid: int) -> bool:
    daemon_pid = _codex_daemon_pid()
    if daemon_pid is None or hook_pid <= 0:
        return False
    try:
        daemon_info = _process_info(daemon_pid)
    except (ReplyError, OSError):
        return False
    current_pid = hook_pid
    visited = set()
    for _ in range(MAX_ANCESTRY_DEPTH):
        if current_pid in visited or current_pid <= 1:
            return False
        visited.add(current_pid)
        if current_pid == daemon_pid:
            try:
                return _process_info(current_pid).start_identity == daemon_info.start_identity
            except (ReplyError, OSError):
                return False
        try:
            current_pid = _process_info(current_pid).parent_pid
        except (ReplyError, OSError):
            return False
    return False


def _codex_thread_metadata(rollout_paths: List[str]) -> Dict[str, Dict[str, Optional[str]]]:
    """Read thread_source and cwd for rollout paths from state_5.sqlite (fallback: session_meta)."""
    import sqlite3

    by_id: Dict[str, str] = {}
    for path in rollout_paths:
        match = CODEX_ROLLOUT.fullmatch(os.path.basename(path))
        if match:
            by_id[match.group(4).lower()] = path
    meta: Dict[str, Dict[str, Optional[str]]] = {}
    db_path = os.path.join(_codex_home(), "state_5.sqlite")
    if by_id and os.path.isfile(db_path):
        try:
            conn = sqlite3.connect("file:{}?mode=ro".format(db_path), uri=True, timeout=1.0)
            try:
                placeholders = ",".join("?" for _ in by_id)
                rows = conn.execute(
                    "SELECT id, thread_source, cwd FROM threads WHERE lower(id) IN ({})".format(placeholders),
                    list(by_id.keys()),
                ).fetchall()
                for tid, thread_source, thread_cwd in rows:
                    path = by_id.get(str(tid).lower())
                    if path:
                        meta[path] = {"thread_source": thread_source, "cwd": thread_cwd}
            finally:
                conn.close()
        except (sqlite3.Error, OSError):
            pass
    for path in rollout_paths:
        if path in meta:
            continue
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as stream:
                first_line = stream.readline(65536)
            entry = json.loads(first_line)
            payload = entry.get("payload") if isinstance(entry, dict) else None
            if isinstance(payload, dict):
                source = payload.get("source")
                is_subagent = isinstance(source, dict) and "subagent" in source
                meta[path] = {
                    "thread_source": "subagent" if is_subagent else "user",
                    "cwd": payload.get("cwd") if isinstance(payload.get("cwd"), str) else None,
                }
        except (OSError, json.JSONDecodeError):
            continue
    return meta


def _open_codex_daemon_rollouts(cwd: Optional[str] = None) -> List[str]:
    """Return open user-thread Codex rollouts held by the shared app-server-daemon."""
    daemon_pid = _codex_daemon_pid()
    if daemon_pid is None:
        return []
    try:
        rollouts = _open_codex_rollouts(daemon_pid)
    except ReplyError:
        return []
    if not rollouts:
        return []
    meta = _codex_thread_metadata(rollouts)
    target_cwd = os.path.realpath(cwd) if isinstance(cwd, str) and cwd else None
    matched = []
    for path in rollouts:
        info = meta.get(path, {})
        thread_source = info.get("thread_source")
        if thread_source is not None and thread_source != "user":
            continue
        if target_cwd:
            thread_cwd = info.get("cwd")
            if not thread_cwd or os.path.realpath(thread_cwd) != target_cwd:
                continue
        matched.append(path)
    return matched


def _open_agy_conversations(pid: int) -> Dict[str, List[tuple]]:
    """Return active conversation DBs and brain dirs open by this exact Antigravity PID."""
    import uuid

    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        raise ReplyError("Antigravity PID must be a positive integer")
    process = _process_info(pid)
    if _agent_path(process.path) != "agy":
        raise ReplyError("foreground process is not Antigravity")
    start_identity = process.start_identity
    names = []
    listed = _darwin_open_files(pid)
    if listed is not None and not any("/antigravity" in name for name in listed):
        listed = None  # lsof also lists folders and mapped files; let it have the last word.

    if sys.platform.startswith("linux"):
        directory = "/proc/{}/fd".format(pid)
        try:
            descriptors = os.listdir(directory)
        except OSError as error:
            raise ReplyError("cannot inspect foreground Antigravity files: {}".format(error))
        if len(descriptors) > 8192:
            raise ReplyError("foreground Antigravity has too many open files to inspect safely")
        for descriptor in descriptors:
            try:
                names.append(os.readlink(os.path.join(directory, descriptor)))
            except FileNotFoundError:
                continue
            except OSError as error:
                raise ReplyError("cannot inspect foreground Antigravity files: {}".format(error))
    elif listed is not None:
        names.extend(listed)
    elif sys.platform == "darwin":
        lsof = "/usr/sbin/lsof"
        try:
            executable = os.lstat(lsof)
        except OSError as error:
            raise ReplyError("macOS lsof is unavailable: {}".format(error))
        if (not stat.S_ISREG(executable.st_mode) or executable.st_uid != 0
                or executable.st_mode & (stat.S_ISUID | stat.S_ISGID | 0o022)):
            raise ReplyError("refusing an untrusted or set-ID lsof executable")
        try:
            proc = subprocess.Popen([lsof, "-n", "-p", str(pid), "-Fn"], stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, close_fds=True)
        except OSError as error:
            raise ReplyError("cannot inspect foreground Antigravity files: {}".format(error))
        output = bytearray()
        selector = selectors.DefaultSelector()
        try:
            if proc.stdout is None:
                raise ReplyError("lsof did not provide an output stream")
            selector.register(proc.stdout, selectors.EVENT_READ)
            eof = False
            deadline = time.monotonic() + OPEN_FILES_TIMEOUT_SECONDS
            while not eof:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    raise ReplyError("foreground Antigravity file inspection timed out")
                chunk = os.read(proc.stdout.fileno(), 8192)
                if not chunk:
                    eof = True
                    break
                output.extend(chunk)
                if len(output) > MAX_OPEN_FILES_OUTPUT:
                    raise ReplyError("foreground Antigravity file list is oversized")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ReplyError("foreground Antigravity file inspection timed out")
            try:
                code = proc.wait(timeout=remaining)
            except subprocess.TimeoutExpired:
                raise ReplyError("foreground Antigravity file inspection timed out")
        finally:
            selector.close()
            if proc.poll() is None:
                try:
                    proc.kill()
                except OSError:
                    pass
                try:
                    proc.wait(timeout=0.2)
                except subprocess.TimeoutExpired:
                    pass
            if proc.stdout is not None:
                proc.stdout.close()
        if code != 0:
            raise ReplyError("cannot inspect foreground Antigravity files (lsof exit {})".format(code))
        try:
            names.extend(line[1:] for line in os.fsdecode(bytes(output)).splitlines() if line.startswith("n"))
        except UnicodeError as error:
            raise ReplyError("foreground Antigravity file paths are malformed: {}".format(error))
    else:
        raise ReplyError("open Antigravity transcript inspection is unsupported on this platform")

    presence_pattern = re.compile(r"^(.*?/antigravity(?:-[^/]+)?)/presence/([0-9a-fA-F-]{36})\.lock$")
    db_pattern = re.compile(r"^(.*?/antigravity(?:-[^/]+)?)/conversations/([0-9a-fA-F-]{36})\.db(?:-wal|-shm)?$")
    brain_pattern = re.compile(r"^(.*?/antigravity(?:-[^/]+)?)/brain/([0-9a-fA-F-]{36})(?:/.*)?$")
    presence_roots = {}
    db_roots = {}
    brain_roots = {}
    for name in names:
        if name.endswith(" (deleted)") or not os.path.isabs(name):
            continue
        match = presence_pattern.match(name)
        if match:
            try:
                conv_id = str(uuid.UUID(match.group(2)))
            except ValueError:
                continue
            presence_roots[conv_id] = match.group(1)
            continue
        match = db_pattern.match(name)
        if match:
            try:
                conv_id = str(uuid.UUID(match.group(2)))
            except ValueError:
                continue
            db_roots[conv_id] = match.group(1)
            continue
        match = brain_pattern.match(name)
        if match:
            try:
                conv_id = str(uuid.UUID(match.group(2)))
            except ValueError:
                continue
            brain_roots[conv_id] = match.group(1)

    def _resolve_transcript(app_root: str, conv_id: str) -> Optional[str]:
        logs_dir = os.path.join(app_root, "brain", conv_id, ".system_generated", "logs")
        for filename in ("transcript_full.jsonl", "transcript.jsonl"):
            candidate = os.path.join(logs_dir, filename)
            try:
                resolved = os.path.realpath(candidate)
                info = os.stat(resolved)
            except OSError:
                continue
            if stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid():
                return resolved
        return None

    def _collect_tier(roots: Dict[str, str]) -> List[tuple]:
        return [(conv_id, _resolve_transcript(app_root, conv_id))
                for conv_id, app_root in sorted(roots.items())]

    presence_matches = _collect_tier(presence_roots) if presence_roots else []
    db_matches = _collect_tier(db_roots) if (not presence_roots and db_roots) else []
    brain_matches = _collect_tier(brain_roots) if (not presence_roots and not db_roots and brain_roots) else []

    current = _process_info(pid)
    if current.start_identity != start_identity or _agent_path(current.path) != "agy":
        raise ReplyError("foreground Antigravity process changed during file inspection")
    return {"presence": presence_matches, "db": db_matches, "brain": brain_matches}


def _is_ancestor(ancestor_pid: int, ancestor_start: str, hook_pid: int, agent: str) -> bool:
    """Require the foreground agent to be the nearest matching native ancestor."""
    if ancestor_pid <= 0 or hook_pid <= 0 or ancestor_pid == hook_pid:
        return False
    current_pid = hook_pid
    visited = set()
    for _ in range(MAX_ANCESTRY_DEPTH):
        if current_pid in visited or current_pid <= 1:
            return False
        visited.add(current_pid)
        try:
            current = _process_info(current_pid)
        except (ReplyError, OSError):
            return False
        if current_pid == ancestor_pid:
            return current.start_identity == ancestor_start
        # A nested/background CLI must not replace its parent's conversation.
        if current_pid != hook_pid and _agent_path(current.path) == agent:
            return False
        current_pid = current.parent_pid
    return False

def _run_rex_process(session: str, block: str) -> Dict[str, Any]:
    return _run_rex_query(["block", "call", "-s", session, "-b", block, "process"])


def _run_rex_title(session: str, block: str) -> Dict[str, Any]:
    return _run_rex_query(["block", "call", "-s", session, "-b", block, "title"])


def _opencode_data_dir() -> str:
    override = os.environ.get("OPENCODE_DATA_DIR")
    if override:
        return os.path.expanduser(override)
    xdg_data = os.environ.get("XDG_DATA_HOME")
    base = os.path.expanduser(xdg_data) if xdg_data else os.path.join(os.path.expanduser("~"), ".local", "share")
    return os.path.join(base, "opencode")


def _opencode_state_dir() -> str:
    override = os.environ.get("OPENCODE_STATE_DIR")
    if override:
        return os.path.expanduser(override)
    xdg_state = os.environ.get("XDG_STATE_HOME")
    base = os.path.expanduser(xdg_state) if xdg_state else os.path.join(os.path.expanduser("~"), ".local", "state")
    return os.path.join(base, "opencode")


def _opencode_db_path() -> Optional[str]:
    candidate = os.path.join(_opencode_data_dir(), "opencode.db")
    try:
        resolved = os.path.realpath(candidate)
        info = os.stat(resolved)
    except OSError:
        return None
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
        return None
    return resolved


def _opencode_title_text(title_info: Dict[str, Any], pid: int) -> Optional[str]:
    if not isinstance(title_info, dict):
        return None
    owner = title_info.get("owner")
    if not isinstance(owner, dict) or owner.get("pid") != pid:
        return None
    raw = title_info.get("title")
    if not isinstance(raw, str):
        return None
    cleaned = raw.strip()
    for prefix in ("OC | ", "OpenCode - ", "OpenCode | "):
        if cleaned.startswith(prefix):
            value = cleaned[len(prefix):].strip()
            return value if value and value != "OpenCode" else None
    return None


def _opencode_tabs_for_cwd(cwd: Optional[str]):
    tabs_file = os.path.join(_opencode_state_dir(), "latest", "tui", "tabs.json")
    try:
        resolved = os.path.realpath(tabs_file)
        info = os.stat(resolved)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_size > 1024 * 1024:
            return [], []
        with open(resolved, "r", encoding="utf-8") as stream:
            data = json.loads(stream.read(1024 * 1024))
    except (OSError, UnicodeError, json.JSONDecodeError):
        return [], []
    if not isinstance(data, dict):
        return [], []

    def _valid_tabs(raw_list) -> List[Dict[str, str]]:
        result = []
        if not isinstance(raw_list, list):
            return result
        for entry in raw_list:
            if not isinstance(entry, dict):
                continue
            sid = entry.get("sessionID")
            title = entry.get("title")
            if isinstance(sid, str) and sid.strip():
                result.append({"sessionID": sid.strip(), "title": title.strip() if isinstance(title, str) else ""})
        return result

    cwd_tabs = []
    cwd_map = data.get("cwd")
    if isinstance(cwd, str) and cwd and isinstance(cwd_map, dict):
        targets = {cwd}
        try:
            targets.add(os.path.realpath(cwd))
        except OSError:
            pass
        seen_ids = set()
        for key, entry in cwd_map.items():
            if not isinstance(key, str) or not isinstance(entry, dict):
                continue
            key_matches = key in targets
            if not key_matches:
                try:
                    key_matches = os.path.realpath(key) in targets
                except OSError:
                    key_matches = False
            if key_matches:
                for tab in _valid_tabs(entry.get("tabs")):
                    if tab["sessionID"] not in seen_ids:
                        seen_ids.add(tab["sessionID"])
                        cwd_tabs.append(tab)

    global_section = data.get("global")
    global_tabs = _valid_tabs(global_section.get("tabs")) if isinstance(global_section, dict) else []
    return cwd_tabs, global_tabs


def _opencode_db_sessions(db_path: str, *, title: Optional[str] = None, cwd: Optional[str] = None) -> List[str]:
    import sqlite3
    from urllib.parse import quote

    target_cwds = set()
    if isinstance(cwd, str) and cwd:
        target_cwds.add(cwd)
        try:
            target_cwds.add(os.path.realpath(cwd))
        except OSError:
            pass

    def _matches_cwd(directory: Any) -> bool:
        if not target_cwds:
            return True
        if not isinstance(directory, str) or not directory:
            return False
        if directory in target_cwds:
            return True
        try:
            return os.path.realpath(directory) in target_cwds
        except OSError:
            return False

    try:
        conn = sqlite3.connect("file:{}?mode=ro".format(quote(db_path, safe="/:")), uri=True, timeout=1.0)
    except sqlite3.Error as error:
        raise ReplyError("cannot open OpenCode database: {}".format(error))
    try:
        tables = {
            row[0]
            for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
        }
        matched = []
        for table in ("session_v2", "session"):
            if table not in tables:
                continue
            if title is not None:
                rows = conn.execute(
                    "SELECT id, directory FROM {} WHERE parent_id IS NULL AND time_archived IS NULL AND title = ?".format(table),
                    (title,),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT id, directory FROM {} WHERE parent_id IS NULL AND time_archived IS NULL".format(table)
                ).fetchall()
            for sid, directory in rows:
                if isinstance(sid, str) and sid and _matches_cwd(directory) and sid not in matched:
                    matched.append(sid)
            if matched:
                break
        return matched
    except sqlite3.Error as error:
        raise ReplyError("cannot query OpenCode sessions: {}".format(error))
    finally:
        conn.close()


def _resolve_opencode_session(pid: int, rex_session: str, rex_block: str, foreground_cwd: Optional[str],
                              pane_title: Optional[Callable[[], Dict[str, Any]]] = None):
    """Resolve the active OpenCode session for this exact foreground PID, failing closed on ambiguity.

    `pane_title` returns the result of a title request already under way.
    """
    db_path = _opencode_db_path()
    if not db_path:
        raise ReplyError("no OpenCode database found; start an OpenCode session and retry")

    try:
        title_info = pane_title() if pane_title else _run_rex_title(rex_session, rex_block)
    except ReplyError:
        title_info = {}
    active_title = _opencode_title_text(title_info, pid)
    cwd_tabs, global_tabs = _opencode_tabs_for_cwd(foreground_cwd)

    if not active_title:
        raise ReplyError("OpenCode pane title does not identify a session; refusing to guess")

    for tab_group, label in ((cwd_tabs, "OpenCode tabs for this directory"), (global_tabs, "global OpenCode tabs")):
        matched = sorted({tab["sessionID"] for tab in tab_group if tab.get("title") == active_title})
        if len(matched) == 1:
            return matched[0], db_path
        if len(matched) > 1:
            raise ReplyError("multiple {} match the active pane title; refusing to guess".format(label))
    if foreground_cwd:
        cwd_matches = _opencode_db_sessions(db_path, title=active_title, cwd=foreground_cwd)
        if len(cwd_matches) == 1:
            return cwd_matches[0], db_path
        if len(cwd_matches) > 1:
            raise ReplyError("multiple OpenCode sessions in this directory match the active pane title; refusing to guess")
    all_matches = _opencode_db_sessions(db_path, title=active_title, cwd=None)
    if len(all_matches) == 1:
        return all_matches[0], db_path
    if len(all_matches) > 1:
        raise ReplyError("multiple OpenCode sessions match the active pane title; refusing to guess")
    raise ReplyError("no OpenCode session matches the active pane title; start a turn and retry")


class RexConnection:
    """One `rex` process that answers many questions about panes, for run_session_replies.py serve.

    Every answer is asked anew. Only questions go through it, so asking again is always safe.
    """

    SCRIPT = """
for line in io.lines() do
  local ask = rex.json.decode(line)
  local ok, result = pcall(rex.call, "com.superlogical.terminal." .. ask.method,
    { session_id = ask.session, block_id = ask.block, args = {} })
  io.write(rex.json.encode({ ok = ok and type(result) == "table", result = ok and result or nil }), "\\n")
  io.flush()
end
"""

    def __init__(self, session: str) -> None:
        self.session = session
        self.lock = threading.Lock()
        self.process: Optional[subprocess.Popen] = None

    def connect(self) -> None:
        """Start the process if it is not running. Without it, every question starts its own."""
        with self.lock:
            if self.process and self.process.poll() is None:
                return
            self.close()
            executable = shutil.which("rex")
            if not executable:
                return
            try:
                self.process = subprocess.Popen(
                    [executable, "--autostart=false", "--timeout", "{}s".format(REX_CLI_TIMEOUT_SECONDS), "do",
                     "-s", self.session, "-e", self.SCRIPT], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL, close_fds=True, bufsize=0)
            except OSError:
                pass

    def close(self) -> None:
        process, self.process = self.process, None
        if process:
            process.kill()
            process.wait()
            process.stdin.close()
            process.stdout.close()

    def ask(self, method: str, session: str, block: str) -> Optional[Dict[str, Any]]:
        """Return the answer, or None if the question needs a process of its own."""
        with self.lock:
            if not self.process or session != self.session:
                return None
            deadline = time.monotonic() + REX_TIMEOUT_SECONDS
            output = b""
            try:
                question = json.dumps({"method": method, "session": session, "block": block}) + "\n"
                os.write(self.process.stdin.fileno(), question.encode("utf-8"))
                while not output.endswith(b"\n"):
                    ready = select.select([self.process.stdout], [], [], max(0, deadline - time.monotonic()))[0]
                    if not ready:
                        self.close()
                        raise ReplyTimeout("Rex foreground process query timed out")
                    chunk = os.read(self.process.stdout.fileno(), 65536)
                    if not chunk or len(output) > MAX_REX_OUTPUT:
                        raise ValueError
                    output += chunk
                answer = json.loads(output.decode("utf-8"))
                if answer["ok"] is True and isinstance(answer["result"], dict):
                    return answer["result"]
            except (OSError, ValueError, KeyError, TypeError):
                pass
            self.close()  # Rex may have restarted. The next request connects again.
            return None


rex_connection: Optional[RexConnection] = None


def _run_rex_query(arguments: List[str], environ=None) -> Dict[str, Any]:
    if rex_connection and environ is None and arguments[:3] == ["block", "call", "-s"] and len(arguments) == 7:
        answer = rex_connection.ask(arguments[6], arguments[3], arguments[5])
        if answer is not None:
            return answer
    executable = shutil.which("rex")
    if not executable:
        raise ReplyError("cannot locate the Rex executable")
    command = [executable, "--autostart=false", "--timeout", "{}s".format(REX_CLI_TIMEOUT_SECONDS), *arguments]
    try:
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, close_fds=True, env=environ)
    except OSError as error:
        raise ReplyError("cannot query the Rex foreground process: {}".format(error))

    output = bytearray()
    started = time.monotonic()
    deadline = started + REX_TIMEOUT_SECONDS
    selector = selectors.DefaultSelector()
    try:
        if process.stdout is None:
            raise ReplyError("Rex process query has no output stream")
        selector.register(process.stdout, selectors.EVENT_READ)
        eof = False
        while not eof:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ReplyTimeout("Rex foreground process query timed out")
            events = selector.select(remaining)
            if not events:
                raise ReplyTimeout("Rex foreground process query timed out")
            for key, _ in events:
                chunk = os.read(key.fd, min(8192, MAX_REX_OUTPUT + 1 - len(output)))
                if not chunk:
                    selector.unregister(key.fileobj)
                    eof = True
                    break
                output.extend(chunk)
                if len(output) > MAX_REX_OUTPUT:
                    raise ReplyError("Rex foreground process result is oversized")
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ReplyTimeout("Rex foreground process query timed out")
        try:
            returncode = process.wait(timeout=remaining)
        except subprocess.TimeoutExpired:
            raise ReplyTimeout("Rex foreground process query timed out")
    except ReplyError:
        raise
    except (OSError, ValueError) as error:
        raise ReplyError("cannot read the Rex foreground process result: {}".format(error))
    finally:
        selector.close()
        if process.poll() is None:
            try:
                process.kill()
            except OSError:
                pass
            try:
                process.wait(timeout=0.2)
            except subprocess.TimeoutExpired:
                pass
        if process.stdout is not None:
            process.stdout.close()

    if returncode != 0:
        if time.monotonic() - started >= REX_CLI_TIMEOUT_SECONDS:
            raise ReplyTimeout("Rex foreground process query timed out")  # Rex hit its own limit.
        raise ReplyError("Rex foreground process query failed (exit {})".format(returncode))
    try:
        result = json.loads(output.decode("utf-8"))
    except (UnicodeError, json.JSONDecodeError) as error:
        raise ReplyError("Rex foreground process result is malformed: {}".format(error))
    if not isinstance(result, dict):
        raise ReplyError("Rex foreground process result must be a JSON object")
    return result


def _recognized_agent(process: Dict[str, Any]) -> Optional[str]:
    last_exit = process.get("last_exit")
    if last_exit is not None and last_exit is not False:
        return None
    foreground = process.get("foreground")
    if not isinstance(foreground, dict):
        return None
    raw_path = foreground.get("path")
    path = raw_path if isinstance(raw_path, str) else ""
    if _clean_executable_name(path) == "cux":
        return "claude"
    matched = _agent_path(path)
    if matched:
        return matched
    argv0 = foreground.get("argv0")
    argv0_base = _clean_executable_name(argv0.lstrip("-")) if isinstance(argv0, str) else ""
    if argv0_base in ("agy", "antigravity"):
        return "agy"
    if argv0_base == "opencode":
        return "opencode"
    if not path:
        if argv0_base == "cux":
            return "claude"
        matched = _agent_path(argv0_base)
        if matched:
            return matched
        name = foreground.get("name")
        if isinstance(name, str):
            name_base = _clean_executable_name(name)
            if name_base == "cux":
                return "claude"
            return _agent_path(name_base)
    return None


def _foreground_pid(process: Dict[str, Any]) -> Optional[int]:
    foreground = process.get("foreground")
    if not isinstance(foreground, dict):
        return None
    pid = foreground.get("pid")
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        return None
    return pid


def _positive_pid(value: str) -> int:
    if not re.fullmatch(r"[1-9][0-9]*", value):
        raise ReplyError("REX_PID must be a positive integer")
    pid = int(value)
    if pid > 2 ** 31 - 1:
        raise ReplyError("REX_PID must be a positive integer")
    return pid


def resolve_scope(agent: str, environ: Optional[Dict[str, str]] = None,
                  hook_pid: Optional[int] = None):
    """Resolve the foreground owner and any CUX-managed native Claude child."""
    if agent not in ("codex", "claude", "agy", "opencode"):
        raise ReplyError("unsupported native agent")
    env = os.environ if environ is None else environ
    if not env.get("REX_BLOCK"):
        return None
    block = _require_token(env["REX_BLOCK"], "Rex block id")
    session = env.get("REX_SESSION")
    if not session:
        # Resolve the inherited block, never the active window or default session.
        query_env = {**os.environ, "REX_BLOCK": block}
        query_env.pop("REX_SESSION", None)
        try:
            location = _run_rex_query(["whoami", "--json"], query_env)
        except ReplyError:
            return None
        if location.get("block_id") != block or not isinstance(location.get("session_id"), str):
            return None
        session = location["session_id"]
    session = _require_token(session, "Rex session id")
    caller = os.getpid() if hook_pid is None else hook_pid
    explicit = env.get("REX_PID")
    if explicit:
        # Retain the existing explicit-launcher/manual binding contract.
        pid = _positive_pid(explicit)
    else:
        process = _run_rex_process(session, block)
        if _recognized_agent(process) != agent:
            return None
        pid = _foreground_pid(process)
        if pid is None:
            return None
    try:
        info = _process_info(pid)
    except (ReplyError, OSError):
        return None
    if agent == "claude" and info.path.rsplit("/", 1)[-1] == "cux":
        child = _cux_native_child(pid, info.start_identity, caller)
        return NativeScope(session, block, pid, child) if child is not None else None
    if not explicit and _agent_path(info.path) != agent:
        return None
    if not _is_ancestor(pid, info.start_identity, caller, agent):
        if not (agent == "codex" and _is_codex_daemon_ancestor(caller)):
            return None
    return NativeScope(session, block, pid)


def rex_scope(agent: str, environ=None, hook_pid=None):
    """Compatibility tuple for helpers that do not need a native child binding."""
    scope = resolve_scope(agent, environ, hook_pid)
    return tuple(scope[:3]) if scope is not None else None


def _cux_native_child(wrapper_pid: int, wrapper_start: str, caller: int):
    child, visited = None, set()
    current = caller
    for _ in range(MAX_ANCESTRY_DEPTH):
        if current <= 1 or current in visited:
            return None
        visited.add(current)
        try:
            info = _process_info(current)
        except (ReplyError, OSError):
            return None
        if current == wrapper_pid:
            return child if info.start_identity == wrapper_start else None
        if current != caller:
            if _agent_path(info.path) == "claude":
                if child is not None:
                    return None  # A nested Claude cannot replace the managed child.
                child = current
            elif info.path.rsplit("/", 1)[-1] == "cux":
                return None
        current = info.parent_pid
    return None


def cux_claude_child(wrapper_pid: int) -> Optional[ProcessInfo]:
    """Return the one Claude process CUX runs, or None. `cux agents` has no hook to name it."""
    try:
        result = subprocess.run(["/bin/ps", "-axo", "pid=,ppid="], stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=REX_TIMEOUT_SECONDS, check=False)
    except subprocess.TimeoutExpired:
        raise ReplyTimeout("process list timed out")
    except (OSError, subprocess.SubprocessError):
        return None
    children = []
    for line in result.stdout.decode("ascii", "replace").splitlines():
        fields = line.split()
        if len(fields) != 2 or fields[1] != str(wrapper_pid) or not fields[0].isdigit():
            continue
        try:
            info = _process_info(int(fields[0]))
        except (ReplyError, OSError):
            continue  # It exited after ps listed it.
        if info.parent_pid == wrapper_pid and _agent_path(info.path) == "claude":
            children.append(info)
    return children[0] if len(children) == 1 else None


def _clean_executable_name(path: str) -> str:
    if not isinstance(path, str) or not path:
        return ""
    base = path.rsplit("/", 1)[-1]
    base = re.sub(r"\s*\(deleted\)$", "", base)
    base = re.sub(r"\.\d+\.old$", "", base)
    return base


def _agent_path(path: str) -> Optional[str]:
    if not isinstance(path, str) or not path:
        return None
    cleaned = re.sub(r"\s*\(deleted\)$", "", path)
    base = _clean_executable_name(cleaned)
    if base == "codex":
        return "codex"
    if base == "claude" or re.search(r"/claude/versions/[0-9.]+$", cleaned):
        return "claude"
    if base in ("agy", "antigravity"):
        return "agy"
    if base == "opencode":
        return "opencode"
    return None
