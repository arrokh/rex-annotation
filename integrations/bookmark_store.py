#!/usr/bin/env python3
"""Private, shared storage for Rex Annotation bookmarks."""
import contextlib
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import stat
import sys
import uuid

SCHEMA_VERSION = 1
MAX_STORE_BYTES = 16 * 1024 * 1024
MAX_REQUEST_BYTES = MAX_STORE_BYTES + 64 * 1024


class BookmarkError(Exception):
    pass


def _data_directory():
    configured = os.environ.get("XDG_DATA_HOME")
    data_home = Path(configured).expanduser() if configured else Path.home() / ".local" / "share"
    if not data_home.is_absolute():
        raise BookmarkError("XDG_DATA_HOME must be an absolute path")
    try:
        data_home.mkdir(mode=0o755, parents=True, exist_ok=True)
        if data_home.is_symlink() or not data_home.is_dir():
            raise BookmarkError("data home must be a real directory")
        directory = data_home / "rex-annotation"
        directory.mkdir(mode=0o700, exist_ok=True)
        if directory.is_symlink() or not directory.is_dir():
            raise BookmarkError("bookmark directory must be a real directory")
        info = directory.stat()
        if hasattr(os, "geteuid") and info.st_uid != os.geteuid():
            raise BookmarkError("bookmark directory is not owned by this user")
        os.chmod(str(directory), 0o700)
        return directory
    except BookmarkError:
        raise
    except OSError as error:
        raise BookmarkError("cannot access private bookmark directory: {}".format(error))


def _require_owned_regular(info, description):
    if not stat.S_ISREG(info.st_mode):
        raise BookmarkError(description + " must be a regular file")
    if hasattr(os, "geteuid") and info.st_uid != os.geteuid():
        raise BookmarkError(description + " is not owned by this user")


@contextlib.contextmanager
def _locked_store():
    directory = _data_directory()
    lock_path = directory / "bookmarks.lock"
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    try:
        descriptor = os.open(str(lock_path), flags, 0o600)
        _require_owned_regular(os.fstat(descriptor), "bookmark lock")
        os.fchmod(descriptor, 0o600)
        fcntl.flock(descriptor, fcntl.LOCK_EX)
    except BookmarkError:
        if "descriptor" in locals():
            os.close(descriptor)
        raise
    except OSError as error:
        if "descriptor" in locals():
            os.close(descriptor)
        raise BookmarkError("cannot lock bookmarks: {}".format(error))
    try:
        yield directory / "bookmarks.json"
    finally:
        fcntl.flock(descriptor, fcntl.LOCK_UN)
        os.close(descriptor)


def _text(value, name, multiline):
    if not isinstance(value, str) or not value.strip():
        raise BookmarkError(name + " must not be blank")
    if any((ord(char) < 32 and char not in ("\n", "\r", "\t")) or ord(char) == 127 for char in value):
        raise BookmarkError(name + " contains an unsupported control character")
    if not multiline and any(char in value for char in "\r\n\t"):
        raise BookmarkError(name + " must be one line")
    return value.strip() if name == "title" else value.replace("\r\n", "\n").replace("\r", "\n")


def _timestamp(value, description):
    if not isinstance(value, str):
        raise BookmarkError("bookmark " + description + " timestamp is invalid")
    try:
        parsed = datetime.strptime(value, "%Y-%m-%dT%H:%M:%S.%fZ")
    except ValueError:
        raise BookmarkError("bookmark " + description + " timestamp is invalid")
    canonical = parsed.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
    if canonical != value:
        raise BookmarkError("bookmark " + description + " timestamp is invalid")
    return value


def _stored_bookmark(value):
    if not isinstance(value, dict):
        raise BookmarkError("bookmark data must contain records")
    required = {"id", "title", "body", "created_at", "updated_at", "revision"}
    if set(value) != required:
        raise BookmarkError("bookmark record has an unsupported shape")
    try:
        identifier = str(uuid.UUID(value["id"]))
    except (ValueError, TypeError, AttributeError):
        raise BookmarkError("bookmark ID is invalid")
    if identifier != value["id"]:
        raise BookmarkError("bookmark ID is invalid")
    title = _text(value["title"], "title", False)
    body = _text(value["body"], "body", True)
    created_at = _timestamp(value["created_at"], "creation")
    updated_at = _timestamp(value["updated_at"], "update")
    if type(value["revision"]) is not int or value["revision"] < 1:
        raise BookmarkError("bookmark revision is invalid")
    return {
        "id": identifier, "title": title, "body": body,
        "created_at": created_at, "updated_at": updated_at,
        "revision": value["revision"],
    }


def _load(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return {"version": SCHEMA_VERSION, "bookmarks": [], "order": []}
    except OSError as error:
        raise BookmarkError("cannot inspect bookmark file: {}".format(error))
    if stat.S_ISLNK(info.st_mode):
        raise BookmarkError("bookmark file must not be a symlink")
    _require_owned_regular(info, "bookmark file")
    if info.st_size > MAX_STORE_BYTES:
        raise BookmarkError("bookmark file is too large")
    try:
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        descriptor = os.open(str(path), flags)
        try:
            _require_owned_regular(os.fstat(descriptor), "bookmark file")
            os.fchmod(descriptor, 0o600)
            with os.fdopen(descriptor, "r", encoding="utf-8") as source:
                descriptor = -1
                document = json.load(source)
        finally:
            if descriptor >= 0:
                os.close(descriptor)
    except BookmarkError:
        raise
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise BookmarkError("cannot read bookmark file: {}".format(error))
    if (not isinstance(document, dict) or type(document.get("version")) is not int
            or document.get("version") != SCHEMA_VERSION or not isinstance(document.get("bookmarks"), list)):
        raise BookmarkError("bookmark file has an unsupported format")
    bookmarks = [_stored_bookmark(item) for item in document["bookmarks"]]
    if len({item["id"] for item in bookmarks}) != len(bookmarks):
        raise BookmarkError("bookmark file contains duplicate IDs")
    order = document.get("order", [])
    if (not isinstance(order, list) or not all(isinstance(item, str) for item in order)
            or len(set(order)) != len(order)):
        raise BookmarkError("bookmark order is invalid")
    return {"version": SCHEMA_VERSION, "bookmarks": bookmarks, "order": order}


def _ordered(bookmarks, order):
    """Latest edit first. Bookmarks the person has put in order keep it, below any added since."""
    place = {identifier: index for index, identifier in enumerate(order)}
    latest = sorted(
        bookmarks,
        key=lambda item: (item["updated_at"], item["created_at"], item["id"]),
        reverse=True,
    )
    return sorted(latest, key=lambda item: place.get(item["id"], -1))


def _write(path, bookmarks, order):
    document = {"version": SCHEMA_VERSION, "bookmarks": bookmarks}
    # Kept outside the records, so that an older version can still read them.
    kept = {bookmark["id"] for bookmark in bookmarks}
    order = [identifier for identifier in order if identifier in kept]
    if order:
        document["order"] = order
    encoded = (json.dumps(document, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    if len(encoded) > MAX_STORE_BYTES:
        raise BookmarkError("bookmark file would be too large")
    import tempfile  # Slow to load, and listing never needs it.

    descriptor, temporary_name = tempfile.mkstemp(prefix=".bookmarks-", dir=str(path.parent))
    temporary = Path(temporary_name)
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "wb") as output:
            descriptor = -1
            output.write(encoded)
            output.flush()
            os.fsync(output.fileno())
        os.replace(str(temporary), str(path))
        try:
            directory_fd = os.open(str(path.parent), os.O_RDONLY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
        except OSError:
            # The atomic replacement already succeeded; do not report a retryable failure.
            pass
    except OSError as error:
        raise BookmarkError("cannot save bookmarks: {}".format(error))
    finally:
        if descriptor >= 0:
            os.close(descriptor)
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def _now():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def _validate_title_body(title, body):
    return _text(title, "title", False), _text(body, "body", True)


def list_bookmarks():
    with _locked_store() as path:
        document = _load(path)
        return _ordered(document["bookmarks"], document["order"])


def create_bookmark(title, body):
    title, body = _validate_title_body(title, body)
    with _locked_store() as path:
        document = _load(path)
        bookmarks, order = document["bookmarks"], document["order"]
        timestamp = _now()
        bookmark = {
            "id": str(uuid.uuid4()), "title": title, "body": body,
            "created_at": timestamp, "updated_at": timestamp, "revision": 1,
        }
        bookmarks.append(bookmark)
        _write(path, bookmarks, order)
        return {"bookmark": bookmark, "bookmarks": _ordered(bookmarks, order)}


def _bookmark_id(value):
    try:
        return str(uuid.UUID(value))
    except (ValueError, TypeError, AttributeError):
        raise BookmarkError("bookmark ID is invalid")


def update_bookmark(identifier, title, body, expected_revision):
    title, body = _validate_title_body(title, body)
    if type(expected_revision) is not int or expected_revision < 1:
        raise BookmarkError("bookmark version is required for an update")
    identifier = _bookmark_id(identifier)
    with _locked_store() as path:
        document = _load(path)
        bookmarks, order = document["bookmarks"], document["order"]
        for bookmark in bookmarks:
            if bookmark["id"] == identifier:
                if bookmark["revision"] != expected_revision:
                    raise BookmarkError("Bookmark changed in another panel; reopen it before saving")
                if order:  # Bookmarks added since the last move have no place yet; the new time must not move them.
                    order = [item["id"] for item in _ordered(bookmarks, order)]
                bookmark["title"], bookmark["body"] = title, body
                bookmark["updated_at"] = _now()
                bookmark["revision"] += 1
                _write(path, bookmarks, order)
                return {"bookmark": bookmark, "bookmarks": _ordered(bookmarks, order)}
        raise BookmarkError("Bookmark no longer exists")


def delete_bookmarks(items):
    """Delete [(identifier, expected_revision)], or nothing if any of them cannot be deleted."""
    wanted = {}
    for identifier, expected_revision in items:
        if type(expected_revision) is not int or expected_revision < 1:
            raise BookmarkError("bookmark version is required for a deletion")
        wanted[_bookmark_id(identifier)] = expected_revision
    if not wanted:
        raise BookmarkError("no bookmark was selected for deletion")
    with _locked_store() as path:
        document = _load(path)
        bookmarks, order = document["bookmarks"], document["order"]
        found = [bookmark for bookmark in bookmarks if bookmark["id"] in wanted]
        if len(found) != len(wanted):
            raise BookmarkError("Bookmark no longer exists")
        if any(bookmark["revision"] != wanted[bookmark["id"]] for bookmark in found):
            raise BookmarkError("Bookmark changed in another panel; reopen it before deleting")
        remaining = [bookmark for bookmark in bookmarks if bookmark["id"] not in wanted]
        _write(path, remaining, order)
        return {"bookmarks": _ordered(remaining, order), "deleted": True}


def move_bookmarks(identifiers, direction):
    """Move bookmarks one place "up" or "down" in the list. Those at the end of the list stay."""
    if direction not in ("up", "down"):
        raise BookmarkError("bookmark direction must be up or down")
    wanted = {_bookmark_id(identifier) for identifier in identifiers}
    if not wanted:
        raise BookmarkError("no bookmark was selected to move")
    with _locked_store() as path:
        document = _load(path)
        listed = _ordered(document["bookmarks"], document["order"])
        before = [bookmark["id"] for bookmark in listed]
        if not wanted.issubset(before):
            raise BookmarkError("Bookmark no longer exists")
        order = before[:] if direction == "up" else before[::-1]
        for index in range(1, len(order)):
            if order[index] in wanted and order[index - 1] not in wanted:
                order[index - 1], order[index] = order[index], order[index - 1]
        if direction == "down":
            order.reverse()
        if order != before:
            _write(path, document["bookmarks"], order)
        return {"bookmarks": _ordered(document["bookmarks"], order)}


def handle(request):
    if not isinstance(request, dict):
        raise BookmarkError("request must be an object")
    operation = request.get("op")
    if operation == "list":
        return {"bookmarks": list_bookmarks()}
    if operation == "create":
        return create_bookmark(request.get("title"), request.get("body"))
    if operation == "update":
        return update_bookmark(request.get("id"), request.get("title"), request.get("body"),
                               request.get("expected_revision"))
    if operation == "delete":
        return delete_bookmarks([(request.get("id"), request.get("expected_revision"))])
    if operation == "delete_many":
        items = request.get("items")
        if not isinstance(items, list) or not all(isinstance(item, dict) for item in items):
            raise BookmarkError("bookmark deletion needs a list of items")
        return delete_bookmarks([(item.get("id"), item.get("expected_revision")) for item in items])
    if operation == "move":
        identifiers = request.get("ids")
        if not isinstance(identifiers, list):
            raise BookmarkError("bookmark move needs a list of IDs")
        return move_bookmarks(identifiers, request.get("direction"))
    raise BookmarkError("unsupported bookmark operation")


def main():
    try:
        raw = sys.stdin.buffer.read(MAX_REQUEST_BYTES + 1)
        if len(raw) > MAX_REQUEST_BYTES:
            raise BookmarkError("bookmark request is too large")
        request = json.loads(raw.decode("utf-8"))
        print(json.dumps(handle(request), ensure_ascii=False))
        return 0
    except (BookmarkError, json.JSONDecodeError, UnicodeError) as error:
        print(str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
