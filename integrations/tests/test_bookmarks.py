import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
STORE = ROOT / "integrations/bookmark_store.py"


class BookmarkStoreTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.data_home = Path(self.temporary.name) / "data"
        self.environment = os.environ.copy()
        self.environment["XDG_DATA_HOME"] = str(self.data_home)

    def request(self, request):
        return subprocess.run(
            [sys.executable, str(STORE)],
            input=json.dumps(request), text=True, capture_output=True,
            env=self.environment, check=True,
        )

    def test_bookmarks_are_shared_by_separate_agent_processes(self):
        created = json.loads(self.request({
            "op": "create", "title": "Review checklist", "body": "Check error paths.\nKeep scope small."
        }).stdout)["bookmark"]
        listed = json.loads(self.request({"op": "list"}).stdout)["bookmarks"]

        self.assertEqual([created], listed)
        self.assertEqual("Review checklist", listed[0]["title"])
        self.assertEqual("Check error paths.\nKeep scope small.", listed[0]["body"])
        self.assertEqual(36, len(listed[0]["id"]))
        store = self.data_home / "rex-annotation" / "bookmarks.json"
        self.assertEqual(0o700, store.parent.stat().st_mode & 0o777)
        self.assertEqual(0o600, store.stat().st_mode & 0o777)


    def test_stale_editor_cannot_overwrite_a_bookmark_changed_elsewhere(self):
        created = json.loads(self.request({
            "op": "create", "title": "Original", "body": "Original body"
        }).stdout)["bookmark"]
        current = json.loads(self.request({
            "op": "update", "id": created["id"], "title": "Changed", "body": "New body",
            "expected_revision": created["revision"],
        }).stdout)["bookmark"]
        self.assertEqual(2, current["revision"])
        self.assertEqual("Changed", current["title"])
        with self.assertRaises(subprocess.CalledProcessError):
            self.request({
                "op": "update", "id": created["id"], "title": "Stale edit", "body": "Old draft",
                "expected_revision": created["revision"],
            })
        with self.assertRaises(subprocess.CalledProcessError):
            self.request({
                "op": "delete", "id": created["id"], "expected_revision": created["revision"],
            })
        stored = json.loads(self.request({"op": "list"}).stdout)["bookmarks"]
        self.assertEqual([current], stored)
        deleted = self.request({
            "op": "delete", "id": current["id"], "expected_revision": current["revision"],
        }).stdout
        self.assertEqual([], json.loads(deleted)["bookmarks"])
        self.assertEqual([], json.loads(self.request({"op": "list"}).stdout)["bookmarks"])

    def test_several_bookmarks_are_deleted_together_or_not_at_all(self):
        first, second, third = (json.loads(self.request({
            "op": "create", "title": title, "body": "Body"}).stdout)["bookmark"] for title in ("One", "Two", "Three"))
        def item(bookmark, revision=1):
            return {"id": bookmark["id"], "expected_revision": revision}
        missing = {"id": "55555555-5555-4555-8555-555555555555", "expected_revision": 1}
        for items in ([item(first), item(second, 2)], [item(first), missing], [item(first), {}], [], None, ["x"]):
            with self.subTest(items=items), self.assertRaises(subprocess.CalledProcessError):
                self.request({"op": "delete_many", "items": items})
            self.assertEqual(3, len(json.loads(self.request({"op": "list"}).stdout)["bookmarks"]))
        left = json.loads(self.request({"op": "delete_many", "items": [item(first), item(third)]}).stdout)["bookmarks"]
        self.assertEqual([second], left)

    def test_bookmarks_keep_the_order_they_are_moved_into(self):
        def ask(**request):
            return json.loads(self.request(request).stdout)["bookmarks"]
        ids = {}
        for title in ("C", "B", "A"):
            ids[title] = json.loads(self.request({"op": "create", "title": title, "body": "Text"}).stdout)["bookmark"]["id"]
        def move(titles, direction):
            return "".join(item["title"] for item in ask(op="move", ids=[ids[title] for title in titles], direction=direction))
        path = self.data_home / "rex-annotation" / "bookmarks.json"
        self.assertEqual(move("A", "up"), "ABC")
        self.assertNotIn("order", json.loads(path.read_text()))  # Nothing moved, so the latest edit stays first.
        self.assertEqual(move("A", "down"), "BAC")
        self.assertEqual(move("AC", "up"), "ACB")
        self.assertEqual(move("AC", "up"), "ACB")  # At the top already.
        self.assertEqual(move("AB", "down"), "CAB")
        listed = ask(op="list")
        ask(op="update", id=ids["B"], title="B", body="Edited", expected_revision=1)
        self.assertEqual([item["id"] for item in ask(op="list")], [item["id"] for item in listed])  # An edit keeps its place.
        ask(op="create", title="New", body="Text")
        newest = ask(op="create", title="Newer", body="Text")
        self.assertEqual("".join(item["title"] for item in newest), "NewerNewCAB")
        ask(op="update", id=newest[1]["id"], title="New", body="Edited", expected_revision=1)
        self.assertEqual([item["id"] for item in ask(op="list")], [item["id"] for item in newest])  # Also one never moved.
        for item in newest[:2]:
            item = next(now for now in ask(op="list") if now["id"] == item["id"])
            ask(op="delete", id=item["id"], expected_revision=item["revision"])
        ask(op="delete", id=ids["A"], expected_revision=1)
        self.assertEqual(json.loads(path.read_text())["order"], [ids["C"], ids["B"]])
        self.assertEqual({len(item) for item in json.loads(path.read_text())["bookmarks"]}, {6})  # Older versions read it.
        for request in ({"ids": [ids["A"]], "direction": "up"}, {"ids": [], "direction": "up"}, {"ids": "x", "direction": "up"},
                        {"ids": [ids["B"]], "direction": "left"}):
            with self.subTest(request=request), self.assertRaises(subprocess.CalledProcessError):
                self.request({"op": "move", **request})

    def test_concurrent_agent_processes_keep_each_created_bookmark(self):
        processes = []
        for index in range(8):
            request = json.dumps({"op": "create", "title": "Item {}".format(index), "body": "Body"})
            process = subprocess.Popen(
                [sys.executable, str(STORE)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, text=True, env=self.environment,
            )
            processes.append((process, request))
        for process, request in processes:
            stdout, stderr = process.communicate(request)
            self.assertEqual(0, process.returncode, stderr)
            self.assertTrue(json.loads(stdout)["bookmark"]["title"].startswith("Item "))
        listed = json.loads(self.request({"op": "list"}).stdout)["bookmarks"]
        self.assertEqual(8, len(listed))
        self.assertEqual({"Item {}".format(index) for index in range(8)}, {item["title"] for item in listed})

    def test_malformed_bookmark_timestamps_are_rejected_without_replacing_data(self):
        directory = self.data_home / "rex-annotation"
        directory.mkdir(parents=True)
        store = directory / "bookmarks.json"
        original = json.dumps({
            "version": 1,
            "bookmarks": [{
                "id": "55555555-5555-4555-8555-555555555555",
                "title": "Valid title", "body": "Valid body",
                "created_at": "2026-01-01T00:00:00.000Z",
                "updated_at": "yesterday",
                "revision": 1,
            }],
        })
        store.write_text(original, encoding="utf-8")
        result = subprocess.run(
            [sys.executable, str(STORE)],
            input=json.dumps({"op": "list"}), text=True, capture_output=True, env=self.environment,
        )
        self.assertNotEqual(0, result.returncode)
        self.assertIn("timestamp", result.stderr)
        self.assertEqual(original, store.read_text(encoding="utf-8"))

    def test_corrupt_bookmark_file_is_not_replaced_by_a_write(self):
        directory = self.data_home / "rex-annotation"
        directory.mkdir(parents=True)
        store = directory / "bookmarks.json"
        store.write_text("not json", encoding="utf-8")
        result = subprocess.run(
            [sys.executable, str(STORE)],
            input=json.dumps({"op": "create", "title": "New", "body": "Text"}),
            text=True, capture_output=True, env=self.environment,
        )
        self.assertNotEqual(0, result.returncode)
        self.assertIn("bookmark file", result.stderr)
        self.assertEqual("not json", store.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
