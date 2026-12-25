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
import native_scope
from session_replies import ReplyError, ReplyTimeout


class NativeScopeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="rex-native-scope-")
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.rex = self.directory / "rex"
        self.log = self.directory / "args.json"
        self.env = {"REX_SESSION": "exact-session", "REX_BLOCK": "exact-block"}
        self.output = {"last_exit": None, "foreground": {"pid": 42, "path": "/opt/codex"}}
        self.write_rex()
        self.environment = mock.patch.dict(os.environ, {"PATH": str(self.directory) + os.pathsep + os.environ["PATH"]})
        self.environment.start()
        self.addCleanup(self.environment.stop)

    def write_rex(self, body=None):
        if body is None:
            body = "import json,sys\nfrom pathlib import Path\nPath({!r}).write_text(json.dumps(sys.argv[1:]))\nprint({!r})\n".format(
                str(self.log), json.dumps(self.output))
        self.rex.write_text("#!" + sys.executable + "\n" + body)
        self.rex.chmod(0o755)

    def graph(self, parents=None, paths=None):
        parents = parents or {100: 50, 50: 42, 42: 1}
        paths = paths or {42: "/opt/codex"}
        def info(pid):
            if pid not in parents:
                raise ReplyError("missing owned test process")
            return native_scope.ProcessInfo(pid, parents[pid], os.geteuid(), "test:" + str(pid), paths.get(pid, "/usr/bin/python3"))
        return info

    def resolve(self, *, env=None, parents=None, paths=None, agent="codex"):
        with mock.patch.object(native_scope, "_process_info", side_effect=self.graph(parents, paths)):
            return native_scope.rex_scope(agent, self.env if env is None else env, 100)

    def test_plain_command_queries_exact_pane_and_verifies_native_ancestor(self):
        self.assertEqual(self.resolve(), ("exact-session", "exact-block", 42))
        self.assertEqual(json.loads(self.log.read_text()), ["--autostart=false", "--timeout", "1s", "block", "call",
                                                           "-s", "exact-session", "-b", "exact-block", "process"])

    def test_missing_session_resolves_only_the_exact_block(self):
        self.write_rex("import sys\nif 'whoami' in sys.argv: print(" + repr(json.dumps({
            "block_id": "exact-block", "session_id": "session:resolved",
        })) + ")\nelse: print(" + repr(json.dumps(self.output)) + ")\n")
        self.assertEqual(self.resolve(env={"REX_BLOCK": "exact-block"}),
                         ("session:resolved", "exact-block", 42))
        self.assertIsNone(self.resolve(env={"REX_BLOCK": "other-block"}))

    def test_outside_or_partial_rex_context_is_noop_without_query(self):
        for env in ({}, {"REX_SESSION": "only-session"}):
            with self.subTest(env=env), mock.patch.object(native_scope, "_run_rex_process") as query:
                self.assertIsNone(self.resolve(env=env))
                query.assert_not_called()

    def test_global_hooks_outside_rex_do_not_even_parse_input(self):
        environment = {key:value for key,value in os.environ.items()
                       if key not in ("REX_SESSION", "REX_BLOCK", "REX_PID", "REX_ANNOTATION_ROOT")}
        for agent in ("codex", "claude"):
            with self.subTest(agent=agent):
                result = subprocess.run([sys.executable, str(ROOT / "integrations" / agent / "hooks/register.py")],
                                        env=environment, input="not JSON and must not be read", text=True,
                                        capture_output=True, timeout=5)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))
        self.assertFalse(self.log.exists())

    def test_background_and_nested_native_clis_cannot_bind_foreground(self):
        self.assertIsNone(self.resolve(parents={100: 50, 50: 1, 42: 1}))
        self.assertIsNone(self.resolve(paths={42: "/opt/codex", 50: "/nested/codex"}))
        self.assertIsNone(self.resolve(env={**self.env, "REX_PID": "42"}, paths={42: "/opt/codex", 50: "/nested/codex"}))

    def test_explicit_launcher_scope_is_supported_without_a_rex_query(self):
        with mock.patch.object(native_scope, "_run_rex_process") as query:
            self.assertEqual(self.resolve(env={**self.env, "REX_PID": "42"}), ("exact-session", "exact-block", 42))
            query.assert_not_called()

    def test_wrong_agent_invalid_pid_and_reused_process_are_rejected(self):
        self.assertIsNone(self.resolve(agent="claude"))
        for pid in (False, 0, -1, "42"):
            with self.subTest(pid=pid):
                self.output["foreground"]["pid"] = pid
                self.write_rex()
                self.assertIsNone(self.resolve())
        with self.assertRaises(ReplyError):
            self.resolve(env={**self.env, "REX_PID": "-1"})
        with mock.patch.object(native_scope, "_process_info", side_effect=self.graph()):
            self.assertFalse(native_scope._is_ancestor(42, "different-start", 100, "codex"))

    def test_versioned_claude_native_executable_is_recognized(self):
        self.output["foreground"]["path"] = "/Users/test/.local/share/claude/versions/2.1.322"
        self.write_rex()
        self.assertEqual(self.resolve(agent="claude", paths={42: self.output["foreground"]["path"]}),
                         ("exact-session", "exact-block", 42))

    def test_cux_is_claude_with_separate_native_child_identity(self):
        self.output['foreground']['path'] = '/opt/cux'
        self.write_rex()
        graph = {100: 60, 60: 50, 50: 42, 42: 1}
        paths = {42: '/opt/cux', 50: '/opt/claude'}
        with mock.patch.object(native_scope, '_process_info', side_effect=self.graph(graph, paths)):
            scope = native_scope.resolve_scope('claude', self.env, 100)
        self.assertEqual(scope[:3], ('exact-session', 'exact-block', 42))
        self.assertEqual(scope.native_child_pid, 50)
        paths[60] = '/nested/claude'
        with mock.patch.object(native_scope, '_process_info', side_effect=self.graph(graph, paths)):
            self.assertIsNone(native_scope.resolve_scope('claude', self.env, 100))

    def test_cux_claude_child_is_its_only_direct_claude_process(self):
        parents = {42: 1, 50: 42, 51: 42, 60: 50, 70: 1}
        paths = {42: "/opt/cux", 50: "/opt/claude", 51: "/opt/helper", 60: "/opt/claude", 70: "/opt/claude"}

        def child():
            listed = "".join("%5d %5d\n" % pair for pair in parents.items()).encode() + b"   99    42\n"
            info = self.graph(parents, paths)
            def lookup(pid):
                if pid == 99:
                    raise ReplyError("process is no longer running")
                return info(pid)
            with mock.patch.object(native_scope.subprocess, "run", return_value=mock.Mock(stdout=listed)), \
                 mock.patch.object(native_scope, "_process_info", side_effect=lookup):
                return native_scope.cux_claude_child(42)

        self.assertEqual(child().pid, 50)
        paths[51] = "/opt/claude"
        self.assertIsNone(child(), "two Claude children are ambiguous")
        paths[50] = paths[51] = "/opt/helper"
        self.assertIsNone(child())
        with mock.patch.object(native_scope.subprocess, "run", side_effect=subprocess.TimeoutExpired("ps", 1)), \
             self.assertRaises(ReplyTimeout):
            native_scope.cux_claude_child(42)

    def test_query_tells_a_rex_timeout_from_a_failure(self):
        self.write_rex("import sys;sys.exit(1)")
        with self.assertRaises(ReplyError) as failed:
            native_scope._run_rex_query(["whoami"])
        self.assertNotIsInstance(failed.exception, ReplyTimeout)
        with mock.patch.object(native_scope, "REX_CLI_TIMEOUT_SECONDS", 0), self.assertRaises(ReplyTimeout):
            native_scope._run_rex_query(["whoami"])

    def test_one_rex_connection_answers_many_questions_and_gives_up_safely(self):
        self.write_rex("""
import json, os, sys, time
if "do" not in sys.argv:
    print(json.dumps({"from": "its own process"})); sys.exit()
for line in sys.stdin:
    ask = json.loads(line)
    if ask["block"] == "gone": sys.exit()
    if ask["block"] == "stalled": time.sleep(5)
    print(json.dumps({"ok": ask["block"] != "refused", "result": {"from": os.getpid(), "asked": ask["method"]}}), flush=True)
""")
        connection = native_scope.RexConnection("session")
        self.addCleanup(connection.close)
        with mock.patch.object(native_scope, "rex_connection", connection):
            own = {"from": "its own process"}
            self.assertEqual(native_scope._run_rex_process("session", "block"), own)  # Not connected yet.
            connection.connect()
            first = native_scope._run_rex_process("session", "block")
            self.assertEqual(first["asked"], "process")
            self.assertEqual(native_scope._run_rex_title("session", "block"), {"from": first["from"], "asked": "title"})
            self.assertEqual(native_scope._run_rex_process("other-session", "block"), own)
            for block in ("refused", "gone"):  # Ask again in a new process, and connect again later.
                self.assertEqual(native_scope._run_rex_process("session", block), own)
                self.assertIsNone(connection.process)
                connection.connect()
                self.assertNotEqual(native_scope._run_rex_process("session", "block")["from"], first["from"])
            with mock.patch.object(native_scope, "REX_TIMEOUT_SECONDS", .2), self.assertRaises(ReplyTimeout):
                native_scope._run_rex_process("session", "stalled")
            self.assertIsNone(connection.process)  # A late answer must not reach the next question.

    def test_query_rejects_malformed_oversized_and_stalled_output(self):
        for body, message in (("print('not-json')", "malformed"),
                              ("print('x' * 65537)", "oversized"),
                              ("import time;time.sleep(5)", "timed out")):
            with self.subTest(message=message):
                self.write_rex(body)
                with self.assertRaisesRegex(ReplyError, message):
                    native_scope._run_rex_process("exact-session", "exact-block")

    def test_cycles_and_deep_ancestry_are_bounded(self):
        with mock.patch.object(native_scope, "_process_info", side_effect=self.graph({100: 50, 50: 100, 42: 1})):
            self.assertFalse(native_scope._is_ancestor(42, "test:42", 100, "codex"))
        parents = {pid: pid - 1 for pid in range(100, 1000)}
        parents[42] = 1
        with mock.patch.object(native_scope, "_process_info", side_effect=self.graph(parents)) as info:
            self.assertFalse(native_scope._is_ancestor(42, "test:42", 999, "codex"))
            self.assertLessEqual(info.call_count, native_scope.MAX_ANCESTRY_DEPTH)

    def test_open_codex_rollouts_come_from_exact_owned_process_file_descriptors(self):
        with tempfile.TemporaryDirectory() as directory:
            transcript = Path(directory) / "sessions/2026/01/02" / (
                "rollout-2026-01-02T03-04-05-11111111-1111-4111-8111-111111111111.jsonl"
            )
            transcript.parent.mkdir(parents=True)
            transcript.write_text("synthetic transcript")
            child = subprocess.Popen([sys.executable, "-c", "import sys,time;f=open(sys.argv[1]);f.read();print('ready',flush=True);time.sleep(10)",
                                      str(transcript)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                self.assertEqual(child.stdout.readline().strip(), "ready")
                info = native_scope.ProcessInfo(child.pid, os.getpid(), os.geteuid(), "test:open-rollout", "/opt/codex")
                with mock.patch.object(native_scope, "_process_info", return_value=info):
                    self.assertEqual(native_scope._open_codex_rollouts(child.pid), [str(transcript.resolve())])
            finally:
                child.terminate()
                child.wait(timeout=3)
                child.stdout.close()
                child.stderr.close()

    @unittest.skipUnless(sys.platform == "darwin", "macOS libproc test")
    def test_darwin_open_files_are_listed_without_lsof_even_when_there_are_many(self):
        paths = []
        for index in range(300):
            path = self.directory / "file-{}".format(index)
            path.write_text("")
            paths.append(str(path.resolve()))
        child = subprocess.Popen([sys.executable, "-c", "import sys,time;f=[open(p) for p in sys.argv[1:]];print('ready',flush=True);time.sleep(10)",
                                  *paths], stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(child.stdout.readline().strip(), "ready")
            self.assertLessEqual(set(paths), set(native_scope._darwin_open_files(child.pid)))
        finally:
            child.terminate()
            child.wait(timeout=3)
            child.stdout.close()
        self.assertIsNone(native_scope._darwin_open_files(child.pid), "an exited process has no list")

    def test_real_owned_child_can_verify_its_parent_without_ps(self):
        parent = os.getpid()
        code = ("import os,sys;sys.path.insert(0,sys.argv[1]);import native_scope;"
                "pid=int(sys.argv[2]);info=native_scope._process_info(pid);"
                "assert native_scope._is_ancestor(pid,info.start_identity,os.getpid(),'codex')")
        result = subprocess.run([sys.executable, "-c", code, str(ROOT / "integrations"), str(parent)],
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_unlinked_or_self_updated_agy_is_recognized_without_foreground_path(self):
        self.assertEqual(
            native_scope._recognized_agent({"last_exit": None, "foreground": {"pid": 42, "name": "agy", "argv0": "agy"}}),
            "agy",
        )
        self.assertEqual(
            native_scope._recognized_agent({"last_exit": None, "foreground": {"pid": 42, "name": "agy"}}),
            "agy",
        )
        self.assertEqual(
            native_scope._recognized_agent({
                "last_exit": None,
                "foreground": {"pid": 42, "path": "/Users/test/.local/bin/agy.1796892061610026000.old"},
            }),
            "agy",
        )
        self.assertEqual(native_scope._agent_path("/Users/test/.local/bin/agy.1796892061610026000.old"), "agy")
        self.assertEqual(native_scope._agent_path("/Users/test/.local/bin/agy (deleted)"), "agy")
        self.assertEqual(native_scope._agent_path("agy"), "agy")
        self.assertEqual(
            native_scope._recognized_agent({"last_exit": None, "foreground": {"pid": 42, "path": "/Users/test/.opencode/bin/opencode", "argv0": "opencode"}}),
            "opencode",
        )
        self.assertEqual(
            native_scope._recognized_agent({"last_exit": None, "foreground": {"pid": 42, "name": "opencode", "argv0": "opencode"}}),
            "opencode",
        )
        self.assertEqual(native_scope._agent_path("/Users/test/.opencode/bin/opencode"), "opencode")
        self.assertIsNone(
            native_scope._recognized_agent({"last_exit": None, "foreground": {"pid": 42, "name": "zsh", "argv0": "-zsh"}})
        )

    @unittest.skipUnless(sys.platform == "darwin", "macOS libproc fallback test")
    def test_darwin_process_info_falls_back_to_bsd_name_when_proc_pidpath_fails(self):
        real_cdll = native_scope.ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)

        class FakeLib:
            proc_pidinfo = real_cdll.proc_pidinfo

            @staticmethod
            def proc_pidpath(_pid, _buf, _size):
                return 0

        with mock.patch.object(native_scope.ctypes, "CDLL", return_value=FakeLib()):
            info = native_scope._darwin_process_info(os.getpid())
        self.assertEqual(info.pid, os.getpid())
        self.assertTrue(info.path)


if __name__ == "__main__":
    unittest.main()
