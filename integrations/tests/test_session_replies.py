import contextlib
import io
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
import uuid
from pathlib import Path
from unittest import mock

INTEGRATIONS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(INTEGRATIONS))
import session_replies as replies  # noqa: E402
import native_scope  # noqa: E402

FIXTURES = Path(__file__).parent / "fixtures"
CODEX_ID = "11111111-1111-4111-8111-111111111111"
CLAUDE_ID = "claude-synthetic-1"


class SessionRepliesTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.state_home = Path(self.temporary.name) / "state"
        self.old_state = os.environ.get("REX_ANNOTATION_STATE_DIR")
        os.environ["REX_ANNOTATION_STATE_DIR"] = str(self.state_home)

    def tearDown(self):
        if self.old_state is None:
            os.environ.pop("REX_ANNOTATION_STATE_DIR", None)
        else:
            os.environ["REX_ANNOTATION_STATE_DIR"] = self.old_state

    def transcript_copy(self, fixture, filename=None):
        destination = Path(self.temporary.name) / (filename or fixture)
        shutil.copyfile(FIXTURES / fixture, destination)
        return str(destination)

    def register(self, agent="codex", path=None, conversation=None, pid=None, session="rex-session", block="b1"):
        if path is None:
            fixture = "codex_session.jsonl" if agent == "codex" else "claude_session.jsonl"
            path = self.transcript_copy(fixture)
        if conversation is None:
            conversation = CODEX_ID if agent == "codex" else CLAUDE_ID
        return replies.register_binding(agent, pid or os.getpid(), session, block, conversation, path)

    def run_cli(self, argv):
        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            status = replies.main(argv)
        return status, stdout.getvalue(), stderr.getvalue()

    def test_codex_extracts_only_visible_assistant_items_oldest_first(self):
        path = self.transcript_copy("codex_session.jsonl")
        result = replies._parse_transcript("codex", path, CODEX_ID)
        self.assertEqual([item["text"] for item in result], ["First answer.", "Second answer.", "Working..."])
        self.assertEqual(result[0]["id"], "codex-reply-1")
        self.assertEqual(result[1]["timestamp"], "2026-01-02T03:04:10.000Z")
        self.assertNotIn("hidden reasoning", json.dumps(result))
        self.assertNotIn("hidden channel reasoning", json.dumps(result))
        self.assertNotIn("secret user prompt", json.dumps(result))
        self.assertNotIn("hidden tool", json.dumps(result))

    def test_claude_extracts_text_blocks_and_strips_terminal_escapes(self):
        path = self.transcript_copy("claude_session.jsonl")
        result = replies._parse_transcript("claude", path, CLAUDE_ID)
        self.assertEqual([item["text"] for item in result], ["First answer.", "Second answer."])
        self.assertEqual(result[0]["id"], "assistant-1")
        self.assertNotIn("hidden reasoning", json.dumps(result))
        self.assertNotIn("hidden sidechain", json.dumps(result))
        self.assertNotIn("hidden compaction summary", json.dumps(result))
        self.assertNotIn("\\u001b", json.dumps(result))

    def test_cli_shape_and_binding_permissions(self):
        home = Path(self.temporary.name) / "codex-home"
        directory = home / "sessions/2026/01/02"
        directory.mkdir(parents=True)
        path = directory / ("rollout-2026-01-02T03-04-05-" + CODEX_ID + ".jsonl")
        path.write_text((FIXTURES / "codex_session.jsonl").read_text(encoding="utf-8"), encoding="utf-8")
        path = str(path)
        record = self.register(path=path)
        directory = Path(record["transcript_path"])
        binding_dir = self.state_home / "rex-annotation" / "reply-bindings"
        binding_file = replies._binding_path(binding_dir, os.getpid(), record["process_start"])
        self.assertEqual(binding_dir.stat().st_mode & 0o777, 0o700)
        self.assertEqual(binding_file.stat().st_mode & 0o777, 0o600)
        metadata = binding_file.read_text(encoding="utf-8")
        self.assertNotIn("First answer", metadata)
        self.assertEqual(directory, Path(path).resolve())

        process = {"foreground":{"pid":os.getpid(),"path":"/opt/homebrew/bin/codex"}}
        process_info = native_scope.ProcessInfo(os.getpid(), 1, os.geteuid(),
                                                replies._process_start_identity(os.getpid()), "/opt/homebrew/bin/codex")
        with mock.patch.object(native_scope, "_run_rex_process", return_value=process), \
             mock.patch.object(native_scope, "_process_info", return_value=process_info), \
             mock.patch.object(native_scope, "_open_codex_rollouts", return_value=[str(Path(path).resolve())]):
            status, stdout, stderr = self.run_cli([
                "replies", "--agent", "codex", "--pid", str(os.getpid()),
                "--session", "rex-session", "--block", "b1",
            ])
            self.assertEqual((status, stderr), (0, ""))
            result = json.loads(stdout)
            self.assertEqual(result["sessionId"], CODEX_ID)
            self.assertEqual(result["replies"][0]["text"], "First answer.")

            status, stdout, stderr = self.run_cli([
                "validate", "--agent", "codex", "--pid", str(os.getpid()),
                "--session", "rex-session", "--block", "b1", "--conversation", CODEX_ID,
            ])
            self.assertEqual((status, stderr), (0, ""))
            self.assertEqual(json.loads(stdout), {"valid": True, "sessionId": CODEX_ID})

    def test_binding_mismatch_and_changed_native_session_fail(self):
        path = self.transcript_copy("codex_session.jsonl")
        self.register(path=path)
        with self.assertRaisesRegex(replies.ReplyError, "rex_block"):
            replies._verified_binding("codex", os.getpid(), "rex-session", "other")
        with self.assertRaisesRegex(replies.ReplyError, "conversation id changed"):
            replies._verified_binding("codex", os.getpid(), "rex-session", "b1", "other-id")

        Path(path).write_text(
            (FIXTURES / "codex_session.jsonl").read_text(encoding="utf-8").replace(CODEX_ID, "22222222-2222-4222-8222-222222222222"),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(replies.ReplyError, "does not match"):
            replies._verified_binding("codex", os.getpid(), "rex-session", "b1", CODEX_ID)

    def test_unregistration_from_old_session_cannot_remove_new_binding(self):
        first = self.transcript_copy("codex_session.jsonl", "first.jsonl")
        second = self.transcript_copy("codex_session.jsonl", "second.jsonl")
        replies.register_binding("codex", os.getpid(), "rex-session", "b1", CODEX_ID, first)
        new_id = "33333333-3333-4333-8333-333333333333"
        Path(second).write_text(
            Path(second).read_text(encoding="utf-8").replace(CODEX_ID, new_id), encoding="utf-8"
        )
        replies.register_binding("codex", os.getpid(), "rex-session", "b1", new_id, second)
        self.assertFalse(replies.unregister_binding("codex", os.getpid(), "rex-session", "b1", CODEX_ID))
        current = replies._verified_binding("codex", os.getpid(), "rex-session", "b1", new_id)
        self.assertEqual(current["transcript_path"], str(Path(second).resolve()))
        with self.assertRaisesRegex(replies.ReplyError, "conversation id changed"):
            replies._verified_binding("codex", os.getpid(), "rex-session", "b1", CODEX_ID)

    def test_stale_process_binding_is_rejected(self):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(0.2)"])
        try:
            path = self.transcript_copy("claude_session.jsonl", "claude-synthetic-1.jsonl")
            self.register("claude", path, CLAUDE_ID, child.pid)
        finally:
            child.wait(timeout=5)
        with self.assertRaisesRegex(replies.ReplyError, "no longer running"):
            replies._verified_binding("claude", child.pid, "rex-session", "b1", CLAUDE_ID)

    def test_reused_pid_start_identity_does_not_reuse_binding(self):
        path = self.transcript_copy("codex_session.jsonl")
        with mock.patch.object(replies, "_process_start_identity", return_value="test-start-1"):
            replies.register_binding("codex", 987654, "rex-session", "b1", CODEX_ID, path)
        with mock.patch.object(replies, "_process_start_identity", return_value="test-start-2"):
            with self.assertRaisesRegex(replies.ReplyError, "no active reply binding"):
                replies._verified_binding("codex", 987654, "rex-session", "b1", CODEX_ID)

    def test_claude_transcript_session_id_precedence(self):
        path = Path(self.transcript_copy("claude_session.jsonl", CLAUDE_ID + ".jsonl"))
        rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
        # The real mismatch affected assistant rows even with other matching rows.
        assistant = rows[1].copy()
        del assistant["sessionId"]
        mismatch = "does not match the active binding"
        for fields, error in (
            ({"sessionId": CLAUDE_ID, "session_id": "other-id"}, None),
            ({"session_id": CLAUDE_ID}, None),
            ({"sessionId": None, "session_id": CLAUDE_ID}, None),
            ({"sessionId": "other-id", "session_id": CLAUDE_ID}, mismatch),
            ({"session_id": "other-id"}, mismatch),
            ({"sessionId": 123, "session_id": CLAUDE_ID}, "Claude transcript session id"),
        ):
            with self.subTest(fields=fields):
                rows[1] = {**assistant, **fields}
                path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
                if error is None:
                    parsed = replies._parse_transcript("claude", str(path), CLAUDE_ID)
                    self.assertEqual([reply["text"] for reply in parsed], ["First answer.", "Second answer."])
                else:
                    with self.assertRaisesRegex(replies.ReplyError, error):
                        replies._parse_transcript("claude", str(path), CLAUDE_ID)

    def test_claude_mismatched_session_and_ambiguous_branch_fail(self):
        path = self.transcript_copy("claude_session.jsonl", "other-session.jsonl")
        data = Path(path).read_text(encoding="utf-8").replace(CLAUDE_ID, "different-session")
        Path(path).write_text(data, encoding="utf-8")
        with self.assertRaisesRegex(replies.ReplyError, "does not match"):
            replies._parse_transcript("claude", path, CLAUDE_ID)

        branch = Path(self.temporary.name) / "branch.jsonl"
        common = {"type": "user", "uuid": "root", "parentUuid": None, "sessionId": CLAUDE_ID, "timestamp": "2026-01-02T03:04:05Z", "message": {"role": "user", "content": []}}
        assistant = {"type": "assistant", "sessionId": CLAUDE_ID, "timestamp": "2026-01-02T03:04:06Z", "message": {"role": "assistant", "content": [{"type": "text", "text": "branch"}]}}
        left = dict(assistant, uuid="left", parentUuid="root")
        right = dict(assistant, uuid="right", parentUuid="root")
        branch.write_text("\n".join(json.dumps(item) for item in (common, left, right)) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(replies.ReplyError, "ambiguous active branch"):
            replies._parse_transcript("claude", str(branch), CLAUDE_ID)

    def test_malformed_control_and_oversized_record_fail_closed(self):
        path = Path(self.temporary.name) / "bad.jsonl"
        path.write_text('{"type":"session_meta"}\nnot json\n', encoding="utf-8")
        with self.assertRaisesRegex(replies.ReplyError, "malformed transcript entry"):
            replies._parse_transcript("codex", str(path), CODEX_ID)

        control = (FIXTURES / "claude_session.jsonl").read_text(encoding="utf-8").replace(
            "Second answer.", "bad\\u0001text"
        )
        path.write_text(control, encoding="utf-8")
        with self.assertRaisesRegex(replies.ReplyError, "control characters"):
            replies._parse_transcript("claude", str(path), CLAUDE_ID)

        path.write_bytes(b"x" * (replies.MAX_TRANSCRIPT_BYTES + 1))
        with self.assertRaisesRegex(replies.ReplyError, "latest transcript record exceeds 4 MiB"):
            replies._parse_transcript("claude", str(path), CLAUDE_ID)

    def test_large_codex_transcript_returns_latest_reply(self):
        path = Path(self.temporary.name) / "large-codex.jsonl"
        header = {"timestamp":"2026-01-02T03:04:05.000Z", "type":"session_meta", "payload":{"id":CODEX_ID}}
        old = {"timestamp":"2026-01-02T03:04:06.000Z", "type":"response_item",
               "payload":{"type":"function_call_output", "output":"old " + "x" * (replies.MAX_TRANSCRIPT_BYTES + 1024)}}
        latest = {"timestamp":"2026-01-02T03:04:07.000Z", "type":"response_item",
                  "payload":{"id":"latest-reply", "type":"message", "role":"assistant",
                             "phase":"final_answer", "content":[{"type":"output_text", "text":"Latest answer."}]}}
        path.write_text("\n".join(json.dumps(row) for row in (header, old, latest)) + "\n", encoding="utf-8")

        result = replies._parse_transcript("codex", str(path), CODEX_ID)
        self.assertEqual([item["id"] for item in result], ["latest-reply"])
        self.assertEqual(result[0]["text"], "Latest answer.")

    def test_large_claude_transcript_returns_latest_reply(self):
        path = Path(self.temporary.name) / (CLAUDE_ID + ".jsonl")
        old = {"type":"summary", "uuid":"old-summary", "parentUuid":None,
               "sessionId":CLAUDE_ID, "summary":"old " + "x" * (replies.MAX_TRANSCRIPT_BYTES + 1024)}
        user = {"type":"user", "uuid":"latest-user", "parentUuid":"old-summary",
                "sessionId":CLAUDE_ID, "timestamp":"2026-01-02T03:04:06.000Z",
                "message":{"role":"user", "content":[]}}
        latest = {"type":"assistant", "uuid":"latest-reply", "parentUuid":"latest-user",
                  "sessionId":CLAUDE_ID, "timestamp":"2026-01-02T03:04:07.000Z",
                  "message":{"role":"assistant", "content":[{"type":"text", "text":"Latest answer."}]}}
        path.write_text("\n".join(json.dumps(row) for row in (old, user, latest)) + "\n", encoding="utf-8")

        result = replies._parse_transcript("claude", str(path), CLAUDE_ID)
        self.assertEqual([item["id"] for item in result], ["latest-reply"])
        self.assertEqual(result[0]["text"], "Latest answer.")

    def test_large_claude_transcript_still_rejects_ambiguous_recent_roots(self):
        path = Path(self.temporary.name) / (CLAUDE_ID + "-ambiguous.jsonl")
        old = {"type":"summary", "uuid":"old-summary", "parentUuid":None,
               "sessionId":CLAUDE_ID, "summary":"old " + "x" * (replies.MAX_TRANSCRIPT_BYTES + 1024)}
        branches = [
            {"type":"user", "uuid":"user-a", "parentUuid":"missing-a", "sessionId":CLAUDE_ID,
             "message":{"role":"user", "content":[]}},
            {"type":"user", "uuid":"user-b", "parentUuid":"missing-b", "sessionId":CLAUDE_ID,
             "message":{"role":"user", "content":[]}},
        ]
        path.write_text("\n".join(json.dumps(row) for row in [old] + branches) + "\n", encoding="utf-8")

        with self.assertRaisesRegex(replies.ReplyError, "ambiguous active branch"):
            replies._parse_transcript("claude", str(path), CLAUDE_ID)

    def test_record_limit_keeps_the_latest_codex_window(self):
        path = Path(self.temporary.name) / "many-codex.jsonl"
        rows = [{"timestamp":"2026-01-02T03:04:05.000Z", "type":"session_meta", "payload":{"id":CODEX_ID}}]
        rows.extend({"type":"event_msg", "payload":{"type":"ignored"}}
                    for _ in range(replies.MAX_TRANSCRIPT_ENTRIES + 1))
        rows.append({"timestamp":"2026-01-02T03:04:07.000Z", "type":"response_item",
                     "payload":{"id":"latest-reply", "type":"message", "role":"assistant",
                                "phase":"final_answer", "content":[{"type":"output_text", "text":"Latest answer."}]}})
        path.write_text("\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8")

        result = replies._parse_transcript("codex", str(path), CODEX_ID)
        self.assertEqual([item["id"] for item in result], ["latest-reply"])

    def test_command_line_reports_helper_errors_without_a_traceback(self):
        # native_scope raises these from its own import of session_replies.
        for agent in ("agy", "opencode"):
            with self.subTest(agent=agent):
                result = subprocess.run([sys.executable, str(INTEGRATIONS / "session_replies.py"), "replies",
                                         "--agent", agent, "--pid", str(os.getpid()), "--session", "s", "--block", "b"],
                                        text=True, capture_output=True)
                self.assertEqual(result.returncode, 1)
                self.assertTrue(result.stderr.startswith("rex-annotation: "), result.stderr)
                self.assertNotIn("Traceback", result.stderr)

    def test_old_codex_rollback_does_not_hide_recent_replies(self):
        path = Path(self.temporary.name) / "old-rollback.jsonl"
        def answer(name):
            return {"timestamp":"2026-01-02T03:04:07.000Z", "type":"response_item",
                    "payload":{"id":name, "type":"message", "role":"assistant",
                               "phase":"final_answer", "content":[{"type":"output_text", "text":name}]}}
        rows = [{"timestamp":"2026-01-02T03:04:05.000Z", "type":"session_meta", "payload":{"id":CODEX_ID}},
                answer("undone"), {"type":"event_msg", "payload":{"type":"thread_rolled_back"}},
                answer("older"), answer("latest")]
        path.write_text("\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8")
        with self.assertRaisesRegex(replies.ReplyError, "rollback"):
            replies._parse_transcript("codex", str(path), CODEX_ID)
        with mock.patch.object(replies, "MAX_TRANSCRIPT_ENTRIES", 2):
            result = replies._parse_transcript("codex", str(path), CODEX_ID)
        self.assertEqual([item["id"] for item in result], ["older", "latest"])

    def test_codex_record_without_an_id_keeps_its_name(self):
        # Bookmarks save this id, so it must stay the hash of the complete record.
        rows = [{"timestamp":"2026-01-02T03:04:05.000Z", "type":"session_meta", "payload":{"id":CODEX_ID}},
                {"timestamp":"2026-01-02T03:04:06.000Z", "type":"response_item", "extra":1,
                 "payload":{"type":"message", "role":"user", "content":[
                     {"type":"input_text", "text":"Look"}, {"type":"input_image", "image_url":"data:IMAGE"}]}},
                {"timestamp":"2026-01-02T03:04:07.000Z", "type":"response_item", "extra":2,
                 "payload":{"type":"message", "role":"assistant", "content":[{"type":"output_text", "text":"Done"}]}}]
        path = Path(self.temporary.name) / "no-ids.jsonl"
        path.write_text("\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8")
        listed, messages, _ = replies.read_conversation("codex", str(path), CODEX_ID)
        self.assertEqual([listed[0]["id"], messages[0]["id"]],
                         [replies._entry_hash(rows[2]), replies._entry_hash(rows[1])])
        entries, _ = replies._read_entries(str(path), "codex", 1024 * 1024, None)
        self.assertNotIn("IMAGE", json.dumps(entries))

    def test_reply_list_keeps_the_newest_replies_and_the_divider(self):
        items = [{"id":str(n), "timestamp":"t", "text":"x" * 10} for n in range(5)]
        last = {"id":"m", "timestamp":"t", "afterReplies":4}
        self.assertEqual(replies.cap_replies(items, last), (items, last))
        with mock.patch.object(replies, "REPLIES_COUNT", 3):
            self.assertEqual(replies.cap_replies(items, last), (items[2:], {**last, "afterReplies":2}))
            self.assertEqual(replies.cap_replies(items, {**last, "afterReplies":1})[1]["afterReplies"], 0)
        with mock.patch.object(replies, "REPLIES_TOTAL_BYTES", 2 * len(json.dumps(items[0]))):
            self.assertEqual(replies.cap_replies(items, None), (items[3:], None))
        with mock.patch.object(replies, "REPLY_BYTES", 10):
            self.assertEqual(replies.cap_replies([{**items[0], "text":"x" * 11}, items[1]], None)[0], [items[1]])
            with self.assertRaisesRegex(replies.ReplyError, "latest reply exceeds"):
                replies.cap_replies([{**items[0], "text":"x" * 11}], None)

    def test_codex_native_hooks_register_refresh_and_remove_exact_session(self):
        path = self.transcript_copy("codex_session.jsonl")
        payload = {
            "hook_event_name": "SessionStart", "session_id": CODEX_ID,
            "transcript_path": path, "cwd": "/synthetic/project", "source": "startup",
        }
        script = INTEGRATIONS / "codex" / "hooks" / "register.py"
        environment = dict(os.environ, REX_SESSION="rex-session", REX_BLOCK="hook-block", REX_PID=str(os.getpid()))
        result = subprocess.run([sys.executable, str(script)], input=json.dumps(payload), text=True, capture_output=True, env=environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        bound = replies._verified_binding("codex", os.getpid(), "rex-session", "hook-block", CODEX_ID)
        self.assertEqual(bound["transcript_path"], str(Path(path).resolve()))

        payload["hook_event_name"] = "SessionEnd"
        payload["reason"] = "other"
        result = subprocess.run([sys.executable, str(script)], input=json.dumps(payload), text=True, capture_output=True, env=environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        with self.assertRaisesRegex(replies.ReplyError, "no active reply binding"):
            replies._verified_binding("codex", os.getpid(), "rex-session", "hook-block", CODEX_ID)

    def test_claude_plugin_hooks_register_stop_refresh_and_remove_session(self):
        path = self.transcript_copy("claude_session.jsonl", "claude-synthetic-1.jsonl")
        payload = {
            "hook_event_name": "SessionStart", "source": "startup", "session_id": CLAUDE_ID,
            "transcript_path": path, "cwd": "/synthetic/project",
        }
        script = INTEGRATIONS / "claude" / "hooks" / "register.py"
        environment = dict(os.environ, REX_SESSION="rex-session", REX_BLOCK="claude-block", REX_PID=str(os.getpid()))
        result = subprocess.run([sys.executable, str(script)], input=json.dumps(payload), text=True, capture_output=True, env=environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            replies._verified_binding("claude", os.getpid(), "rex-session", "claude-block", CLAUDE_ID)["transcript_path"],
            str(Path(path).resolve()),
        )

        payload["hook_event_name"] = "Stop"
        payload["last_assistant_message"] = "not persisted by the hook"
        result = subprocess.run([sys.executable, str(script)], input=json.dumps(payload), text=True, capture_output=True, env=environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        payload["hook_event_name"] = "SessionEnd"
        payload["reason"] = "other"
        result = subprocess.run([sys.executable, str(script)], input=json.dumps(payload), text=True, capture_output=True, env=environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        with self.assertRaisesRegex(replies.ReplyError, "no active reply binding"):
            replies._verified_binding("claude", os.getpid(), "rex-session", "claude-block", CLAUDE_ID)

    def test_codex_skill_script_registers_exact_thread_id(self):
        home = Path(self.temporary.name) / "codex-home"
        sessions = home / "sessions" / "2026" / "01" / "02"
        sessions.mkdir(parents=True)
        transcript = sessions / "rollout-2026-01-02T03-04-05-{}.jsonl".format(CODEX_ID)
        transcript.write_text((FIXTURES / "codex_session.jsonl").read_text(encoding="utf-8"), encoding="utf-8")
        environment = dict(
            os.environ,
            CODEX_HOME=str(home),
            CODEX_THREAD_ID=CODEX_ID,
            REX_SESSION="rex-session",
            REX_BLOCK="skill-block",
            REX_PID=str(os.getpid()),
        )
        script = INTEGRATIONS / "codex" / "skills" / "rex-annotation" / "scripts" / "register_current.py"
        result = subprocess.run([sys.executable, str(script)], text=True, capture_output=True, env=environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(CODEX_ID, result.stdout)
        binding = replies._verified_binding("codex", os.getpid(), "rex-session", "skill-block", CODEX_ID)
        self.assertEqual(binding["transcript_path"], str(transcript.resolve()))

    def test_skill_outside_codex_names_the_agent_in_the_pane(self):
        binaries = Path(self.temporary.name) / "bin"
        binaries.mkdir()
        script = INTEGRATIONS / "codex" / "skills" / "rex-annotation" / "scripts" / "register_current.py"
        environment = {key: value for key, value in os.environ.items()
                       if key not in ("CODEX_THREAD_ID", "REX_SESSION", "REX_PID")}
        environment.update(PATH=str(binaries) + os.pathsep + os.environ["PATH"], REX_BLOCK="skill-block")

        def run(foreground):
            process = json.dumps({"foreground": {"pid": os.getpid(), **foreground}})
            location = json.dumps({"session_id": "s", "block_id": "skill-block"})
            (binaries / "rex").write_text(
                "#!/bin/sh\ncase \"$*\" in *whoami*) echo '{}';; *) echo '{}';; esac\n".format(location, process))
            (binaries / "rex").chmod(0o700)
            return subprocess.run([sys.executable, str(script)], text=True, capture_output=True, env=environment)

        root = Path("/tmp/rex-annotate-pi-{}".format(os.getuid()))
        root.mkdir(mode=0o700, exist_ok=True)
        path = root / "{}.sock".format(os.getpid())
        self.addCleanup(lambda: path.unlink(missing_ok=True))
        pi = {"path": "/opt/homebrew/bin/node", "argv0": "pi"}
        missing = run(pi)
        self.assertEqual(missing.returncode, 1)
        self.assertIn("/reload", missing.stderr)
        self.assertNotIn("CODEX_THREAD_ID", missing.stderr)

        requests = []
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(path))
            server.listen()

            def serve():
                for answer in ({"ok": True}, {"ok": False, "error": "Pi process/pane binding changed"}):
                    connection, _ = server.accept()
                    with connection:
                        requests.append(json.loads(connection.makefile().readline()))
                        connection.sendall(json.dumps(answer).encode())

            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            connected, refused = run(pi), run(pi)
            thread.join(5)
        self.assertEqual((connected.returncode, connected.stderr), (0, ""))
        self.assertIn("no registration is needed", connected.stdout)
        self.assertEqual(requests[0], {"version": 1, "pid": os.getpid(), "session": "s", "block": "skill-block", "op": "status"})
        self.assertEqual(refused.returncode, 1)
        self.assertIn("binding changed", refused.stderr)

        claude = run({"path": "/opt/homebrew/bin/claude"})
        self.assertEqual(claude.returncode, 1)
        self.assertIn("Claude Code", claude.stderr)
        self.assertIn("CODEX_THREAD_ID", run({"path": "/opt/homebrew/bin/codex"}).stderr)

    def test_codex_skill_transcript_lookup_uses_exact_thread_and_rejects_ambiguity(self):
        home = Path(self.temporary.name) / "codex-home"
        sessions = home / "sessions" / "2026" / "01" / "02"
        sessions.mkdir(parents=True)
        exact = sessions / "rollout-2026-01-02T03-04-05-{}.jsonl".format(CODEX_ID)
        exact.write_text((FIXTURES / "codex_session.jsonl").read_text(encoding="utf-8"), encoding="utf-8")
        other_id = "22222222-2222-4222-8222-222222222222"
        unrelated = sessions / "rollout-2026-01-02T23-59-59-{}.jsonl".format(other_id)
        unrelated.write_text("not a transcript we read\n", encoding="utf-8")
        self.assertEqual(replies.find_codex_transcript(CODEX_ID, str(home)), str(exact.resolve()))

        second = sessions / "rollout-2026-01-02T03-04-06-{}_{}.jsonl".format(CODEX_ID, str(uuid.uuid4()))
        second.write_text((FIXTURES / "codex_session.jsonl").read_text(encoding="utf-8"), encoding="utf-8")
        with self.assertRaisesRegex(replies.ReplyError, "multiple Codex rollouts"):
            replies.find_codex_transcript(CODEX_ID, str(home))

    def test_agy_extracts_visible_planner_responses_and_optional_user_prompts(self):
        agy_id = "33333333-3333-4333-8333-333333333333"
        transcript = Path(self.temporary.name) / "transcript_full.jsonl"
        rows = [
            {"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE",
             "created_at": "2026-12-06T12:00:00Z",
             "content": "<USER_REQUEST>\nFix the wrapping bug\n</USER_REQUEST>\n<ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>"},
            {"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
             "created_at": "2026-12-06T12:00:05Z", "tool_calls": [{"name": "read_file"}]},
            {"step_index": 2, "source": "MODEL", "type": "GENERIC", "status": "DONE",
             "created_at": "2026-12-06T12:00:06Z", "content": "tool output"},
            {"step_index": 3, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
             "created_at": "2026-12-06T12:00:10Z", "content": "First line\r\nSecond line"},
        ]
        transcript.write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")

        plain = replies._parse_transcript("agy", str(transcript), agy_id)
        self.assertEqual(len(plain), 1)
        self.assertEqual(plain[0]["id"], f"{agy_id}:step-3")
        self.assertEqual(plain[0]["text"], "First line\nSecond line")
        self.assertNotIn("prompt", plain[0])

        other_id = "44444444-4444-4444-8444-444444444444"
        other_plain = replies._parse_transcript("agy", str(transcript), other_id)
        self.assertEqual(other_plain[0]["id"], f"{other_id}:step-3")
        self.assertNotEqual(plain[0]["id"], other_plain[0]["id"])

        with_prompts = replies._parse_transcript("agy", str(transcript), agy_id, include_prompts=True)
        self.assertEqual(with_prompts[0]["prompt"], "Fix the wrapping bug")

        codex_path = self.transcript_copy("codex_session.jsonl")
        codex_with_prompts = replies._parse_transcript("codex", codex_path, CODEX_ID, include_prompts=True)
        self.assertTrue(any("prompt" in item for item in codex_with_prompts))

    def test_opencode_v2_and_v1_extract_visible_replies_prompts_and_respect_revert(self):
        import sqlite3

        db_v2 = Path(self.temporary.name) / "opencode.db"
        conn = sqlite3.connect(str(db_v2))
        conn.executescript("""
            CREATE TABLE session_v2 (
                id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT NOT NULL,
                title TEXT, revert TEXT, time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL, time_archived INTEGER
            );
            CREATE TABLE session_message (
                id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL,
                seq INTEGER NOT NULL, time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL, data TEXT NOT NULL
            );
            CREATE TABLE session_part (
                message_id TEXT NOT NULL, session_id TEXT NOT NULL, ordinal INTEGER NOT NULL,
                type TEXT NOT NULL, time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL, data TEXT NOT NULL,
                PRIMARY KEY (message_id, ordinal)
            );
        """)
        sid = "ses_test_v2"
        conn.execute(
            "INSERT INTO session_v2 VALUES (?, NULL, ?, ?, ?, 1000, 5000, NULL)",
            (sid, "/tmp/work", "LinkedIn outreach", json.dumps({"messageID": "msg_reverted"})),
        )
        conn.executemany(
            "INSERT INTO session_message VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                ("msg_u1", sid, "user", 1, 1797530641907, 1797530641907, json.dumps({"text": "Draft the SOP"})),
                ("msg_a1_tool", sid, "assistant", 2, 1797530642000, 1797530642000, json.dumps({"content": []})),
                ("msg_a1_text", sid, "assistant", 3, 1797530644595, 1797530644595, json.dumps({"content": []})),
                ("msg_u2", sid, "user", 4, 1797530650000, 1797530650000, json.dumps({"text": "Inline legacy turn"})),
                ("msg_a2_inline", sid, "assistant", 5, 1797530651000, 1797530651000,
                 json.dumps({"content": [{"type": "reasoning", "text": "hidden"}, {"type": "text", "text": "Inline reply"}]})),
                ("msg_reverted", sid, "assistant", 6, 1797530660000, 1797530660000,
                 json.dumps({"content": [{"type": "text", "text": "Should be excluded by revert"}]})),
            ],
        )
        conn.executemany(
            "INSERT INTO session_part VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                ("msg_a1_tool", sid, 0, "reasoning", 1797530642000, 1797530642000, json.dumps({"type": "reasoning", "text": "thinking"})),
                ("msg_a1_tool", sid, 1, "tool", 1797530642100, 1797530642100, json.dumps({"type": "tool", "name": "read"})),
                ("msg_a1_text", sid, 0, "reasoning", 1797530644500, 1797530644500, json.dumps({"type": "reasoning", "text": "plan"})),
                ("msg_a1_text", sid, 1, "text", 1797530644595, 1797530644595, json.dumps({"type": "text", "text": "First\r\nReply"})),
                ("msg_a1_text", sid, 2, "text", 1797530644596, 1797530644596, json.dumps({"type": "text", "text": "Ignored", "ignored": True})),
            ],
        )
        conn.commit()
        conn.close()

        parsed = replies._parse_transcript("opencode", str(db_v2), sid, include_prompts=True)
        self.assertEqual([r["id"] for r in parsed], ["msg_a1_text", "msg_a2_inline"])
        self.assertEqual(parsed[0]["text"], "First\nReply")
        self.assertEqual(parsed[0]["prompt"], "Draft the SOP")
        self.assertEqual(parsed[0]["timestamp"], "2026-12-17T18:04:04.595Z")
        self.assertEqual(parsed[1]["text"], "Inline reply")
        self.assertEqual(parsed[1]["prompt"], "Inline legacy turn")

        # OpenCode v1 schema fallback
        db_v1 = Path(self.temporary.name) / "opencode_v1.db"
        conn = sqlite3.connect(str(db_v1))
        conn.executescript("""
            CREATE TABLE session (
                id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT NOT NULL,
                title TEXT NOT NULL, revert TEXT, time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL, time_archived INTEGER
            );
            CREATE TABLE message (
                id TEXT PRIMARY KEY, session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL
            );
            CREATE TABLE part (
                id TEXT PRIMARY KEY, message_id TEXT NOT NULL, session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL
            );
        """)
        sid1 = "ses_test_v1"
        conn.execute("INSERT INTO session VALUES (?, NULL, ?, ?, NULL, 1000, 2000, NULL)", (sid1, "/tmp/work", "Legacy"))
        conn.executemany(
            "INSERT INTO message VALUES (?, ?, ?, ?, ?)",
            [
                ("m1", sid1, 1788135780000, 1788135780000, json.dumps({"role": "user"})),
                ("m2", sid1, 1788135780619, 1788135780703, json.dumps({"role": "assistant"})),
            ],
        )
        conn.executemany(
            "INSERT INTO part VALUES (?, ?, ?, ?, ?, ?)",
            [
                ("p1", "m1", sid1, 1788135780000, 1788135780000, json.dumps({"type": "text", "text": "Hello v1"})),
                ("p2", "m2", sid1, 1788135780619, 1788135780703, json.dumps({"type": "text", "text": "V1 answer"})),
            ],
        )
        conn.commit()
        conn.close()

        parsed_v1 = replies._parse_transcript("opencode", str(db_v1), sid1, include_prompts=True)
        self.assertEqual(len(parsed_v1), 1)
        self.assertEqual(parsed_v1[0]["id"], "m2")
        self.assertEqual(parsed_v1[0]["text"], "V1 answer")
        self.assertEqual(parsed_v1[0]["prompt"], "Hello v1")

        # OpenCode v1 keeps the newest window of MAX_TRANSCRIPT_ENTRIES and respects revert beyond the limit.
        db_v1_long = Path(self.temporary.name) / "opencode_v1_long.db"
        conn = sqlite3.connect(str(db_v1_long))
        conn.executescript("""
            CREATE TABLE session (
                id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT NOT NULL,
                title TEXT NOT NULL, revert TEXT, time_created INTEGER NOT NULL,
                time_updated INTEGER NOT NULL, time_archived INTEGER
            );
            CREATE TABLE message (
                id TEXT PRIMARY KEY, session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL
            );
            CREATE TABLE part (
                id TEXT PRIMARY KEY, message_id TEXT NOT NULL, session_id TEXT NOT NULL,
                time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL
            );
        """)
        sid_long = "ses_v1_long"
        conn.execute(
            "INSERT INTO session VALUES (?, NULL, ?, ?, ?, 1000, 9000, NULL)",
            (sid_long, "/tmp/work", "Long v1", json.dumps({"messageID": "m09"})),
        )
        for idx in range(1, 11):
            mid = f"m{idx:02d}"
            role = "user" if idx % 2 == 1 else "assistant"
            ts = 1788135780000 + idx * 1000
            conn.execute("INSERT INTO message VALUES (?, ?, ?, ?, ?)", (mid, sid_long, ts, ts, json.dumps({"role": role})))
            conn.execute("INSERT INTO part VALUES (?, ?, ?, ?, ?, ?)",
                         (f"p{idx:02d}", mid, sid_long, ts, ts, json.dumps({"type": "text", "text": f"{role}-{idx}"})))
        conn.commit()
        conn.close()

        with mock.patch.object(replies, "MAX_TRANSCRIPT_ENTRIES", 4):
            kept_replies, kept_messages, last_msg = replies.read_conversation("opencode", str(db_v1_long), sid_long, include_prompts=True)
        self.assertEqual([r["id"] for r in kept_replies], ["m06", "m08"])
        self.assertEqual([r["text"] for r in kept_replies], ["assistant-6", "assistant-8"])
        self.assertEqual([r["prompt"] for r in kept_replies], ["user-5", "user-7"])
        self.assertEqual([m["id"] for m in kept_messages], ["m05", "m07"])
        self.assertEqual(last_msg["id"], "m07")
        self.assertEqual(last_msg["afterReplies"], 1)

        # The message list reads past the recent records when they hold too few messages,
        # and stops at the revert, in both database versions.
        with mock.patch.object(replies, "MAX_TRANSCRIPT_ENTRIES", 2):
            for database, session, expected in ((db_v1_long, sid_long, ["m01", "m03", "m05", "m07"]),
                                                (db_v2, sid, ["msg_u1", "msg_u2"])):
                _, typed, _, _ = replies._read_conversation("opencode", str(database), session, "messages")
                self.assertEqual([m["id"] for m in typed], expected)
            with mock.patch.object(replies, "MESSAGES_COUNT", 1):
                _, typed, _, _ = replies._read_conversation("opencode", str(db_v1_long), sid_long, "messages")
                self.assertEqual([m["id"] for m in typed], ["m07"])

    def test_cli_stale_binding_returns_actionable_error(self):
        path = self.transcript_copy("claude_session.jsonl")
        self.register("claude", path, CLAUDE_ID)
        status, stdout, stderr = self.run_cli([
            "validate", "--agent", "claude", "--pid", str(os.getpid()),
            "--session", "wrong-rex-session", "--block", "b1", "--conversation", CLAUDE_ID,
        ])
        self.assertEqual(status, 1)
        self.assertEqual(stdout, "")
        self.assertIn("does not match rex_session", stderr)

    def test_binding_follows_a_pane_that_moved_to_another_rex_session(self):
        self.register("claude")
        here, other = ({"foreground": {"pid": pid, "path": "/opt/homebrew/bin/claude"}} for pid in (os.getpid(), 1))
        command = ["validate", "--agent", "claude", "--pid", str(os.getpid()),
                   "--session", "new-session", "--block", "b1", "--conversation", CLAUDE_ID]
        with mock.patch.object(replies, "_claude_background_binding", return_value=None), \
             mock.patch.object(native_scope, "_run_rex_process", return_value=other) as query:
            self.assertIn("does not match rex_session", self.run_cli(command)[2])
            query.return_value = here
            self.assertEqual(self.run_cli(command)[0], 0)
            query.assert_called_with("new-session", "b1")
            # The next SessionStart must still be able to retire the old record.
            self.assertTrue(replies.invalidate_binding("claude", os.getpid(), "new-session", "b1"))
        with self.assertRaisesRegex(replies.ReplyError, "no active reply binding"):
            replies._current_binding(os.getpid(), "claude", "rex-session", "b1")


    def claude_rows(self, rows):
        entries, parent = [], None
        for index, row in enumerate(rows):
            entry = {"uuid": row.get("uuid", "e{}".format(index)), "parentUuid": parent,
                     "sessionId": CLAUDE_ID, "timestamp": "2026-01-02T03:04:{:02d}.000Z".format(index)}
            entry.update(row)
            parent = entry["uuid"]
            entries.append(entry)
        path = Path(self.temporary.name) / (CLAUDE_ID + ".jsonl")
        path.write_text("\n".join(json.dumps(item) for item in entries) + "\n", encoding="utf-8")
        return str(path)

    @staticmethod
    def claude_user(content, **flags):
        row = {"type": "user", "message": {"role": "user", "content": content}}
        row.update(flags)
        return row

    @staticmethod
    def claude_assistant(text):
        return {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": text}]}}

    def test_claude_messages_keep_only_what_the_user_typed(self):
        path = self.claude_rows([
            dict(self.claude_user("First question"), uuid="typed-1"),
            self.claude_assistant("Answer one"),
            self.claude_user("<task-notification>\n<task-id>t1</task-id>\n</task-notification>"),
            self.claude_assistant("Answer two"),
            dict(self.claude_user([
                {"type": "text", "text": "<system-reminder>hook context</system-reminder>"},
                {"type": "text", "text": "Second\r\n\tquestion \u001b[31mred\u001b[0m\u0007"},
                {"type": "image", "source": {"type": "base64", "data": "hidden"}},
            ]), uuid="typed-2"),
            self.claude_assistant("Answer three"),
            self.claude_user([{"type": "text", "text": "[Request interrupted by user]"}]),
            self.claude_user("<command-name>/model</command-name>\n<command-args></command-args>"),
            self.claude_user("<local-command-stdout>Set model</local-command-stdout>"),
            self.claude_user("expanded skill text", isMeta=True),
            self.claude_user("This session is being continued from a previous conversation.",
                             isCompactSummary=True, isVisibleInTranscriptOnly=True),
            dict(self.claude_user('<pasted_content id="p1">\nline A\nline B\n</pasted_content id="p1">\nplease review'),
                 uuid="typed-3"),
        ])
        replies_list, messages, last = replies.read_conversation("claude", path, CLAUDE_ID)
        self.assertEqual([item["text"] for item in replies_list], ["Answer one", "Answer two", "Answer three"])
        self.assertEqual([(item["id"], item["text"]) for item in messages], [
            ("typed-1", "First question"),
            ("typed-2", "Second\n\tquestion red"),
            ("typed-3", "line A\nline B\nplease review"),
        ])
        self.assertEqual(last, {"id": "typed-3", "timestamp": "2026-01-02T03:04:11.000Z", "afterReplies": 3})

    def test_claude_slash_commands_sent_to_the_agent_count_as_messages(self):
        # Shapes from Claude Code transcripts: a command the agent receives is followed by its
        # expanded instructions (isMeta); a built-in local command by <local-command-stdout>.
        path = self.claude_rows([
            dict(self.claude_user("<command-message>implement</command-message>\n<command-name>/implement</command-name>\n"
                                  "<command-args>the plan,\nand verify it</command-args>"), uuid="cmd-1"),
            self.claude_user("Instructions for the implement skill", isMeta=True),
            self.claude_assistant("Implemented."),
            dict(self.claude_user("<command-message>review</command-message>\n<command-name>/review</command-name>"), uuid="cmd-2"),
            self.claude_user("Instructions for the review skill", isMeta=True),
            self.claude_assistant("Reviewed."),
            self.claude_user("<command-name>/model</command-name>\n<command-message>model</command-message>\n"
                             "<command-args>opus</command-args>"),
            self.claude_user("<local-command-stdout>Set model to opus</local-command-stdout>"),
        ])
        _, messages, last = replies.read_conversation("claude", path, CLAUDE_ID)
        self.assertEqual([(item["id"], item["text"]) for item in messages],
                         [("cmd-1", "/implement the plan,\nand verify it"), ("cmd-2", "/review")])
        self.assertEqual((last["id"], last["afterReplies"]), ("cmd-2", 1))

    def test_last_message_counts_only_replies_older_than_it(self):
        path = self.claude_rows([
            dict(self.claude_user("Start"), uuid="typed-1"),
            self.claude_assistant("Old answer"),
            dict(self.claude_user("Follow up"), uuid="typed-2"),
            self.claude_assistant("New answer"),
            self.claude_assistant("Newest answer"),
            self.claude_user("<task-notification>done</task-notification>"),
        ])
        _, _, last = replies.read_conversation("claude", path, CLAUDE_ID)
        self.assertEqual(last["id"], "typed-2")
        self.assertEqual(last["afterReplies"], 1)
        empty = self.claude_rows([self.claude_assistant("Only an answer")])
        self.assertIsNone(replies.read_conversation("claude", empty, CLAUDE_ID)[2])

    def test_claude_messages_include_ones_sent_while_the_agent_worked(self):
        def queued(prompt, mode="prompt", kind="human"):
            return {"type": "attachment", "attachment": {
                "type": "queued_command", "prompt": prompt, "commandMode": mode,
                "origin": {"kind": kind}, "humanTurn": kind == "human"}}
        path = self.claude_rows([
            dict(self.claude_user("Start the work"), uuid="typed-1"),
            self.claude_assistant("Working on it"),
            dict(queued("also update the docs"), uuid="queued-1"),
            dict(queued("ls -la", mode="bash"), uuid="queued-bash"),
            dict(queued("from a hook", kind="system"), uuid="queued-system"),
            self.claude_assistant("Docs updated too"),
        ])
        _, messages, last = replies.read_conversation("claude", path, CLAUDE_ID)
        self.assertEqual([(item["id"], item["text"]) for item in messages],
                         [("typed-1", "Start the work"), ("queued-1", "also update the docs")])
        self.assertEqual(last["afterReplies"], 1)

    def test_codex_messages_skip_injected_context(self):
        path = Path(self.temporary.name) / "codex-context.jsonl"
        def user(text, second):
            return {"timestamp": "2026-01-02T03:04:{:02d}.000Z".format(second), "type": "response_item",
                    "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]}}
        rows = [
            {"timestamp": "2026-01-02T03:04:00.000Z", "type": "session_meta", "payload": {"id": CODEX_ID}},
            user("# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>rules</INSTRUCTIONS>", 1),
            user("<environment_context>\n  <cwd>/repo</cwd>\n</environment_context>", 2),
            user("<user_instructions>legacy</user_instructions>", 3),
            user("Please fix the bug", 4),
            {"timestamp": "2026-01-02T03:04:05.000Z", "type": "response_item", "payload": {
                "id": "codex-reply-1", "type": "message", "role": "assistant", "phase": "final_answer",
                "content": [{"type": "output_text", "text": "Fixed."}]}},
            user("<turn_aborted>interrupted</turn_aborted>", 6),
        ]
        path.write_text("\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8")
        _, messages, last = replies.read_conversation("codex", str(path), CODEX_ID)
        self.assertEqual([item["text"] for item in messages], ["Please fix the bug"])
        self.assertEqual(last["afterReplies"], 0)

    def test_codex_messages_skip_context_elements_and_image_tags(self):
        # Shapes recorded from Codex CLI 0.172 rollouts: each context block is one XML-style element.
        path = Path(self.temporary.name) / "codex-elements.jsonl"
        def user(blocks, second):
            return {"timestamp": "2026-01-02T03:04:{:02d}.000Z".format(second), "type": "response_item",
                    "payload": {"type": "message", "role": "user", "content": blocks}}
        def text(value):
            return {"type": "input_text", "text": value}
        rows = [
            {"timestamp": "2026-01-02T03:04:00.000Z", "type": "session_meta", "payload": {"id": CODEX_ID}},
            user([text("<skill>\n<name>review</name>\n<path>/skills/review/SKILL.md</path>\n</skill>")], 1),
            user([text("<user_action>\n  <context>User initiated a review task.</context>\n</user_action>")], 2),
            user([text("<recommended_plugins>\nHere is a list of plugins.\n</recommended_plugins>"),
                  text("<environment_context>\n  <cwd>/repo</cwd>\n</environment_context>")], 3),
            user([text('<image name=[Image #1] path="/tmp/shot.png">'), {"type": "input_image", "image_url": "data:"},
                  text("</image>"), text("What is wrong in this screenshot?")], 4),
            user([text("<div> stays open in the header")], 5),
        ]
        path.write_text("\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8")
        _, messages, _ = replies.read_conversation("codex", str(path), CODEX_ID)
        self.assertEqual([item["text"] for item in messages],
                         ["What is wrong in this screenshot?", "<div> stays open in the header"])

    def test_message_without_a_time_is_listed_after_the_entry_before_it(self):
        path = Path(self.temporary.name) / "codex-untimed.jsonl"
        def user(value, timestamp=None):
            row = {"type": "response_item", "payload": {"type": "message", "role": "user",
                                                        "content": [{"type": "input_text", "text": value}]}}
            if timestamp:
                row["timestamp"] = timestamp
            return row
        rows = [
            {"timestamp": "2026-01-02T03:04:00.000Z", "type": "session_meta", "payload": {"id": CODEX_ID}},
            user("first", "2026-01-02T03:04:01.000Z"),
            {"timestamp": "2026-01-02T03:04:05.000Z", "type": "response_item", "payload": {
                "id": "codex-reply-1", "type": "message", "role": "assistant", "phase": "final_answer",
                "content": [{"type": "output_text", "text": "Answer"}]}},
            user("second, with no time"),
        ]
        path.write_text("\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8")
        _, messages, last = replies.read_conversation("codex", str(path), CODEX_ID)
        self.assertEqual([(item["text"], item["timestamp"]) for item in messages],
                         [("first", "2026-01-02T03:04:01.000Z"), ("second, with no time", "")])
        self.assertEqual(last, {"id": messages[1]["id"], "timestamp": "", "afterReplies": 1})

    def test_agy_messages_use_the_user_request(self):
        agy_id = "33333333-3333-4333-8333-333333333333"
        path = Path(self.temporary.name) / "agy.jsonl"
        rows = [
            {"step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE",
             "created_at": "2026-12-06T12:00:00Z",
             "content": "<USER_REQUEST>\nFix the wrapping bug\nin two places\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>"},
            {"step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
             "created_at": "2026-12-06T12:00:10Z", "content": "Done"},
        ]
        path.write_text("\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8")
        _, messages, last = replies.read_conversation("agy", str(path), agy_id)
        self.assertEqual(messages[0]["text"], "Fix the wrapping bug\nin two places")
        self.assertEqual(messages[0]["id"], agy_id + ":step-0")
        self.assertEqual(last["afterReplies"], 0)

    def test_message_list_keeps_the_newest_within_its_caps(self):
        messages = [{"id": "m{}".format(i), "timestamp": "t", "text": "x" * 10} for i in range(5)]
        kept, truncated = replies.cap_messages(messages, total_bytes=35, message_bytes=1000)
        self.assertTrue(truncated)
        self.assertEqual([item["id"] for item in kept], ["m2", "m3", "m4"])
        kept, truncated = replies.cap_messages([{"id": n, "timestamp": "t", "text": "x"} for n in range(26)])
        self.assertEqual(([item["id"] for item in kept], truncated), (list(range(1, 26)), True))
        kept, truncated = replies.cap_messages([{"id": "big", "timestamp": "t", "text": "é" * 10}],
                                               total_bytes=1000, message_bytes=7)
        self.assertFalse(truncated)
        self.assertEqual(kept[0]["text"], "ééé")
        self.assertTrue(kept[0]["truncated"])

    def test_cli_replies_report_last_message_and_messages_op_returns_full_text(self):
        home = Path(self.temporary.name) / "codex-home"
        directory = home / "sessions/2026/01/02"
        directory.mkdir(parents=True)
        path = directory / ("rollout-2026-01-02T03-04-05-" + CODEX_ID + ".jsonl")
        path.write_text((FIXTURES / "codex_session.jsonl").read_text(encoding="utf-8"), encoding="utf-8")
        self.register(path=str(path))
        process = {"foreground": {"pid": os.getpid(), "path": "/opt/homebrew/bin/codex"}}
        process_info = native_scope.ProcessInfo(os.getpid(), 1, os.geteuid(),
                                                replies._process_start_identity(os.getpid()), "/opt/homebrew/bin/codex")
        common = ["--agent", "codex", "--pid", str(os.getpid()), "--session", "rex-session", "--block", "b1"]
        with mock.patch.object(native_scope, "_run_rex_process", return_value=process), \
             mock.patch.object(native_scope, "_process_info", return_value=process_info), \
             mock.patch.object(native_scope, "_open_codex_rollouts", return_value=[str(path.resolve())]):
            status, stdout, stderr = self.run_cli(["replies", *common, "--include-prompts"])
            self.assertEqual((status, stderr), (0, ""))
            self.assertEqual(json.loads(stdout)["lastMessage"],
                             {"id": json.loads(stdout)["lastMessage"]["id"],
                              "timestamp": "2026-01-02T03:04:06.000Z", "afterReplies": 0})
            status, stdout, stderr = self.run_cli(["messages", *common])
            self.assertEqual((status, stderr), (0, ""))
            result = json.loads(stdout)
            self.assertEqual(result["sessionId"], CODEX_ID)
            self.assertEqual([item["text"] for item in result["messages"]], ["secret user prompt"])
            self.assertFalse(result["truncated"])

    def test_serve_answers_each_request_like_a_process_of_its_own(self):
        path = self.transcript_copy("claude_session.jsonl")
        self.register("claude", path)
        script = str(Path(replies.__file__).with_name("run_session_replies.py"))
        environment = dict(os.environ, PATH="/nonexistent")  # No Rex and no Claude: only this process answers.
        common = ["--agent", "claude", "--pid", str(os.getpid()), "--session", "rex-session", "--block", "b1"]
        requests = [["replies", *common], ["replies", *common[:-1], "other-pane"], ["bad"], ["replies", *common]]
        def run(arguments, text=""):
            return subprocess.run([sys.executable, script, *arguments], input=text, text=True, capture_output=True,
                                  env=environment, timeout=30)
        served = run(["serve", "--session", "rex-session"], "".join(json.dumps(item) + "\n" for item in requests))
        self.assertEqual((served.returncode, served.stderr), (0, ""))
        answers = [line.split(" ", 1) for line in served.stdout.splitlines()]
        self.assertEqual([int(status) for status, _ in answers], [0, 1, 2, 0])
        for request, (status, text) in zip(requests, answers):
            alone = run(request)
            self.assertEqual(alone.returncode, int(status))
            self.assertEqual(json.loads(text), json.loads(alone.stdout) if status == "0" else alone.stderr)
        self.assertEqual(run(["serve", "--session", "rex-session"]).stdout, "")

    def test_a_read_started_from_an_outdated_binding_is_not_used(self):
        """The pane had one conversation when it was last bound, and the checks now find another."""
        def record(name):
            return {"transcript_path": self.temporary.name + "/" + name, "conversation_id": name,
                    "rex_session": "rex-session", "rex_block": "b1", "agent": "codex"}
        bound, shown = record("bound"), record("shown")
        for item in (bound, shown):
            Path(item["transcript_path"]).write_text("")
        for broken in (False, True):
            read = []
            def conversation(_agent, _path, name, *_args, **_options):
                read.append(name)
                if broken and name == "bound":
                    raise replies.ReplyError("the old transcript is damaged")
                return [{"id": name, "timestamp": "", "text": name}], [], None, False
            common = ["--agent", "codex", "--pid", str(os.getpid()), "--session", "rex-session", "--block", "b1"]
            with self.subTest(broken=broken), \
                 mock.patch.object(replies, "_current_binding", side_effect=lambda *_: (Path("x"), bound)), \
                 mock.patch.object(replies, "_current_or_recover_binding", return_value=(Path("x"), shown)), \
                 mock.patch.object(replies, "_ensure_binding_unchanged"), \
                 mock.patch.object(replies, "_read_conversation", side_effect=conversation):
                status, stdout, stderr = self.run_cli(["replies", *common])
                self.assertEqual((status, stderr), (0, ""))
                self.assertEqual(json.loads(stdout)["sessionId"], "shown")
                self.assertEqual([item["text"] for item in json.loads(stdout)["replies"]], ["shown"])
                self.assertEqual(sorted(read), ["bound", "shown"])  # It did start early, and was dropped.


if __name__ == "__main__":
    unittest.main()
