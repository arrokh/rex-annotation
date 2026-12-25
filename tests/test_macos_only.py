"""Tests of macOS system interfaces that Linux does not have (libproc, sandbox-exec).

Linux CI skips this file, and only this file. Keep portable tests elsewhere.
"""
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


@unittest.skipUnless(sys.platform == "darwin", "needs macOS libproc and sandbox-exec")
class MacOSOnlyTests(unittest.TestCase):
    def test_process_identity_works_inside_network_denied_sandbox_without_ps(self):
        script = ("import os,sys;sys.dont_write_bytecode=True;sys.path.insert(0," + repr(str(ROOT/'integrations')) + ");"
                  "import session_replies as r;first=r._process_start_identity(os.getpid());"
                  "assert first==r._process_start_identity(os.getpid());print(first)")
        result = subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)", sys.executable, "-I", "-c", script],
                                capture_output=True, text=True, timeout=8)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout.strip(), r"^darwin:\d+:\d+$")

    def test_darwin_open_files_are_listed_without_lsof_even_when_there_are_many(self):
        temp = tempfile.TemporaryDirectory(prefix="rex-macos-open-files-")
        self.addCleanup(temp.cleanup)
        directory = Path(temp.name)
        paths = []
        for index in range(300):
            path = directory / "file-{}".format(index)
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
