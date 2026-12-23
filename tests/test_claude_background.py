"""A pane can show a Claude Code background session whose REPL runs in Claude's daemon.

The pane's foreground process is then only a client: `claude attach <id>`, or an
interactive session moved into agent view. The Rex title and `claude agents --json`
responses below copy the shapes recorded from Rex 1.0.1 and Claude Code 2.1.353.
"""

import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "integrations"))
import session_replies as replies
import native_scope
import claude_background

FIXTURE = ROOT / "integrations/tests/fixtures/claude_session.jsonl"
CLAUDE = "/Users/someone/.local/share/claude/versions/2.1.353"
SHOWN_ID = "65c04d68-8591-46c8-93e6-61789fefcca8"
OTHER_ID = "cb9a2f93-f594-4ba7-af7c-4d35491d2564"
SHOWN_NAME = "@work/wip siap ke @work/done"


class ClaudeBackgroundTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.config = self.root / "claude"
        env = mock.patch.dict(os.environ, {"REX_ANNOTATION_STATE_DIR": str(self.root / "state"),
                                           "CLAUDE_CONFIG_DIR": str(self.config)})
        env.start()
        self.addCleanup(env.stop)
        self.pid = os.getpid()
        info = native_scope.ProcessInfo(self.pid, 1, os.geteuid(), replies._process_start_identity(self.pid), CLAUDE)
        patcher = mock.patch.object(native_scope, "_process_info", return_value=info)
        patcher.start()
        self.addCleanup(patcher.stop)

    def transcript(self, session_id, label):
        path = self.config / "projects" / "-Users-someone-work-lovina" / (session_id + ".jsonl")
        path.parent.mkdir(parents=True, exist_ok=True)
        # The fixture's first reply is the text blocks "First " and "answer.".
        text = FIXTURE.read_text().replace("claude-synthetic-1", session_id).replace('"text":"First "', '"text":"' + label + ' "')
        path.write_text(text)
        return path

    def background(self, session_id, name, pid=10506):
        return {"pid": pid, "cwd": "/Users/someone/work/lovina", "kind": "background", "startedAt": 1797722864466,
                "sessionId": session_id, "name": name, "status": "busy"}

    def interactive(self, session_id, name):
        return {"pid": self.pid, "cwd": "/Users/someone/work/lovina", "kind": "interactive", "startedAt": 1797722864466,
                "sessionId": session_id, "name": name, "status": "idle"}

    def run_cli(self, title, sessions, *arguments, title_owner=None):
        pane_title = {"title": title, "owner": {"pid": self.pid if title_owner is None else title_owner, "name": "2.1.353"}}
        output, errors = io.StringIO(), io.StringIO()
        with mock.patch.object(claude_background, "_pane_title", return_value=pane_title), \
             mock.patch.object(claude_background, "_running_sessions", return_value=sessions) as listed, \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            code = replies.main(list(arguments) + ["--agent", "claude", "--pid", str(self.pid),
                                                   "--session", "owned-session", "--block", "owned-block"])
        self.listed = listed
        return code, output.getvalue(), errors.getvalue()

    def replies_of(self, output):
        payload = json.loads(output)
        return payload["sessionId"], [reply["text"] for reply in payload["replies"]]

    def test_attach_pane_reads_the_background_session_it_shows(self):
        # `claude attach ab4ad674`: no hook ever binds the attach client.
        self.transcript(SHOWN_ID, "Background")
        self.transcript(OTHER_ID, "Other")
        sessions = [self.background(OTHER_ID, "Claude Code CLI login prompt frequency", pid=25694),
                    self.background(SHOWN_ID, SHOWN_NAME)]
        code, output, errors = self.run_cli(SHOWN_NAME, sessions, "replies")
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.replies_of(output), (SHOWN_ID, ["Background answer.", "Second answer."]))
        # It asks the pane's own Claude binary, before and after reading the transcript.
        self.assertEqual([call.args for call in self.listed.call_args_list], [(CLAUDE,), (CLAUDE,)])

    def test_agent_view_pane_reads_the_shown_session_not_its_own_parked_one(self):
        own_id = "8490d50f-e71a-4345-9400-d0cb2e71540a"
        own = self.transcript(own_id, "Parked")
        replies.register_binding("claude", self.pid, "owned-session", "owned-block", own_id, str(own))
        self.transcript(SHOWN_ID, "Background")
        # The parked interactive session is not listed; the pane title names the fork it shows.
        code, output, errors = self.run_cli(SHOWN_NAME, [self.background(SHOWN_ID, SHOWN_NAME)], "replies")
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.replies_of(output), (SHOWN_ID, ["Background answer.", "Second answer."]))

    def test_pane_showing_its_own_session_keeps_its_hook_binding(self):
        own_id = "8490d50f-e71a-4345-9400-d0cb2e71540a"
        own = self.transcript(own_id, "Own")
        replies.register_binding("claude", self.pid, "owned-session", "owned-block", own_id, str(own))
        self.transcript(SHOWN_ID, "Background")
        sessions = [self.interactive(own_id, "Reply list"), self.background(SHOWN_ID, SHOWN_NAME)]
        code, output, errors = self.run_cli("Reply list", sessions, "replies")
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.replies_of(output), (own_id, ["Own answer.", "Second answer."]))

    def test_title_set_by_another_process_is_not_trusted(self):
        self.transcript(SHOWN_ID, "Background")
        code, _, errors = self.run_cli(SHOWN_NAME, [self.background(SHOWN_ID, SHOWN_NAME)], "replies", title_owner=1)
        self.assertEqual(code, 1)
        self.assertIn("no active reply binding", errors)
        self.listed.assert_not_called()

    def test_two_background_sessions_with_the_shown_name_are_refused(self):
        self.transcript(SHOWN_ID, "Background")
        self.transcript(OTHER_ID, "Other")
        sessions = [self.background(SHOWN_ID, SHOWN_NAME), self.background(OTHER_ID, SHOWN_NAME, pid=25694)]
        code, output, errors = self.run_cli(SHOWN_NAME, sessions, "replies")
        self.assertEqual((code, output), (1, ""))
        self.assertIn("several Claude background sessions", errors)

    def cux_pane(self, own_id=None):
        """CUX is the pane's foreground process and Claude its child, which hooks bind to own_id."""
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        self.addCleanup(child.wait, 3)
        self.addCleanup(child.terminate)
        paths = {self.pid: "/Users/someone/.local/bin/cux", child.pid: CLAUDE}
        patcher = mock.patch.object(native_scope, "_process_info", side_effect=lambda pid: native_scope.ProcessInfo(
            pid, self.pid if pid != self.pid else 1, os.geteuid(), replies._process_start_identity(pid),
            paths.get(pid, "/bin/other")))
        patcher.start()
        self.addCleanup(patcher.stop)
        if own_id is not None:
            own = self.transcript(own_id, "Own")
            replies.register_binding("claude", self.pid, "owned-session", "owned-block", own_id, str(own),
                                     native_child_pid=child.pid)
        return child

    def test_cux_agents_pane_without_a_hook_binding_reads_the_shown_session(self):
        # `cux agents` runs no session of its own, so no hook ever binds the pane.
        self.cux_pane()
        self.transcript(SHOWN_ID, "Background")
        code, output, errors = self.run_cli(SHOWN_NAME, [self.background(SHOWN_ID, SHOWN_NAME)], "replies")
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.replies_of(output), (SHOWN_ID, ["Background answer.", "Second answer."]))

    def test_cux_pane_reads_the_background_session_it_shows(self):
        # After /clear, Claude continued the pane's new, empty session in a background fork.
        self.cux_pane("8490d50f-e71a-4345-9400-d0cb2e71540a")
        self.transcript(SHOWN_ID, "Background")
        sessions = [self.background(SHOWN_ID, SHOWN_NAME)]
        code, output, errors = self.run_cli(SHOWN_NAME, sessions, "replies")
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.replies_of(output), (SHOWN_ID, ["Background answer.", "Second answer."]))
        # CUX cannot list sessions; its Claude child's binary can.
        self.assertEqual([call.args for call in self.listed.call_args_list], [(CLAUDE,), (CLAUDE,)])
        code, _, errors = self.run_cli(SHOWN_NAME, sessions, "validate", "--conversation", SHOWN_ID)
        self.assertEqual(code, 0, errors)

    def test_cux_pane_showing_its_own_session_keeps_its_hook_binding(self):
        own_id = "8490d50f-e71a-4345-9400-d0cb2e71540a"
        child = self.cux_pane(own_id)
        self.transcript(SHOWN_ID, "Background")
        # Claude lists the child's PID, not CUX's. A background session may share the name.
        sessions = [{**self.interactive(own_id, SHOWN_NAME), "pid": child.pid}, self.background(SHOWN_ID, SHOWN_NAME)]
        code, output, errors = self.run_cli(SHOWN_NAME, sessions, "replies")
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.replies_of(output), (own_id, ["Own answer.", "Second answer."]))

    def test_cux_pane_whose_claude_child_exited_is_refused(self):
        child = self.cux_pane("8490d50f-e71a-4345-9400-d0cb2e71540a")
        self.transcript(SHOWN_ID, "Background")
        child.terminate()
        child.wait(timeout=3)
        code, _, errors = self.run_cli(SHOWN_NAME, [self.background(SHOWN_ID, SHOWN_NAME)], "replies")
        self.assertEqual(code, 1)
        self.assertIn("native child process changed or exited", errors)
        self.listed.assert_not_called()

    def own_pane_replies(self, **failure):
        """Read a pane whose hook binding is an old session, while one lookup step fails."""
        own_id = "8490d50f-e71a-4345-9400-d0cb2e71540a"
        own = self.transcript(own_id, "Own")
        replies.register_binding("claude", self.pid, "owned-session", "owned-block", own_id, str(own))
        title = {"title": SHOWN_NAME, "owner": {"pid": self.pid, "name": "2.1.353"}}
        output, errors = io.StringIO(), io.StringIO()
        with mock.patch.object(native_scope, "_run_rex_query", **failure.get("title", {"return_value": title})), \
             mock.patch.object(claude_background.os, "access", return_value=True), \
             mock.patch.object(claude_background.subprocess, "run", **failure.get("agents", {})), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            code = replies.main(["replies", "--agent", "claude", "--pid", str(self.pid),
                                 "--session", "owned-session", "--block", "owned-block"])
        return code, output.getvalue(), errors.getvalue()

    def test_lookup_timeout_is_reported_instead_of_showing_an_old_session(self):
        for failure in ({"title": {"side_effect": replies.ReplyTimeout("slow")}},
                        {"agents": {"side_effect": subprocess.TimeoutExpired("claude", 5)}}):
            with self.subTest(failure=failure):
                code, output, errors = self.own_pane_replies(**failure)
                self.assertEqual((code, output), (1, ""))
                self.assertIn("could not check in time which Claude session this pane shows", errors)

    def test_unsupported_lookup_still_uses_the_hook_binding(self):
        # An older Rex has no title method, and an older Claude rejects `agents --json`.
        for failure in ({"title": {"side_effect": replies.ReplyError("exit 1")}},
                        {"agents": {"return_value": mock.Mock(returncode=1, stdout=b"")}}):
            with self.subTest(failure=failure):
                code, output, errors = self.own_pane_replies(**failure)
                self.assertEqual(code, 0, errors)
                self.assertEqual(self.replies_of(output)[1], ["Own answer.", "Second answer."])

    def test_messages_tab_reads_the_shown_session(self):
        self.transcript(SHOWN_ID, "Background")
        code, output, errors = self.run_cli(SHOWN_NAME, [self.background(SHOWN_ID, SHOWN_NAME)], "messages")
        self.assertEqual(code, 0, errors)
        payload = json.loads(output)
        self.assertEqual(payload["sessionId"], SHOWN_ID)
        self.assertEqual([message["text"] for message in payload["messages"]][:1], ["secret user prompt"])

    def test_validate_accepts_the_shown_session_and_rejects_a_changed_one(self):
        self.transcript(SHOWN_ID, "Background")
        sessions = [self.background(SHOWN_ID, SHOWN_NAME)]
        code, output, errors = self.run_cli(SHOWN_NAME, sessions, "validate", "--conversation", SHOWN_ID)
        self.assertEqual(code, 0, errors)
        self.assertEqual(json.loads(output), {"valid": True, "sessionId": SHOWN_ID})
        # /clear in the background session gives it a new session id before the notes are sent.
        cleared = "11111111-1111-4111-8111-111111111111"
        self.transcript(cleared, "Cleared")
        code, _, errors = self.run_cli(SHOWN_NAME, [self.background(cleared, SHOWN_NAME)], "validate", "--conversation", SHOWN_ID)
        self.assertEqual(code, 1)
        self.assertIn("conversation id changed", errors)

    def test_new_background_session_without_a_transcript_shows_no_replies(self):
        code, output, errors = self.run_cli(SHOWN_NAME, [self.background(SHOWN_ID, SHOWN_NAME)], "replies")
        self.assertEqual(code, 0, errors)
        self.assertEqual(self.replies_of(output), (SHOWN_ID, []))

    def test_malformed_session_id_never_reaches_a_file_pattern(self):
        code, _, errors = self.run_cli(SHOWN_NAME, [self.background("../*", SHOWN_NAME)], "replies")
        self.assertEqual(code, 1)
        self.assertIn("session id is malformed", errors)


if __name__ == "__main__":
    unittest.main()
