#!/usr/bin/env python3
"""Run session_replies.py. Python saves the compiled form of a module, but not of a script.

`serve --session REX_SESSION` answers many requests in one process, so that a view does not wait
for Python to start. A request is a line with the arguments as a JSON list. The answer is a line
with the exit status, a space, and the output: JSON as printed, or the error text as a JSON string.
Every request runs all its checks again; nothing is kept between them. It ends with its input.
"""
import contextlib
import io
import json
import sys

import native_scope
from session_replies import main


def serve(session):
    native_scope.rex_connection = native_scope.RexConnection(session)
    native_scope.rex_connection.connect()
    for line in sys.stdin:
        output, errors = io.StringIO(), io.StringIO()
        try:
            native_scope.rex_connection.connect()
            with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
                status = main(json.loads(line))
        except SystemExit as stop:  # From argparse.
            status = stop.code if isinstance(stop.code, int) else 1
        except Exception as error:
            status = 1
            errors.write("{}: {}".format(type(error).__name__, error))
        text = output.getvalue().strip() if status == 0 else json.dumps(errors.getvalue())
        sys.stdout.write("{} {}\n".format(status, text))
        sys.stdout.flush()
    native_scope.rex_connection.close()
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1:3] == ["serve", "--session"]:
        sys.exit(serve(sys.argv[3]))
    if "--session" in sys.argv[:-1] and ("codex" in sys.argv or "opencode" in sys.argv):
        # These ask Rex more than one question, so let one process answer them all.
        native_scope.rex_connection = native_scope.RexConnection(sys.argv[sys.argv.index("--session") + 1])
        native_scope.rex_connection.connect()
    try:
        sys.exit(main())
    finally:
        if native_scope.rex_connection:
            native_scope.rex_connection.close()
