#!/usr/bin/env python3
"""Measure how long each Annotate/Bookmark key takes to finish drawing.

Runs the real views in a real Neovim TUI on a pseudo-terminal. Each sample is the time from
writing a key to the last byte Neovim draws for it. Output after a 40 ms pause belongs to
background work, not to the key. No Rex, agent, or user data is used.

  python3 scripts/bench-interactions.py --save before.json
  python3 scripts/bench-interactions.py --compare before.json
  python3 scripts/bench-interactions.py --root /path/to/another/checkout
"""
import argparse
import fcntl
import json
import multiprocessing
import os
import pty
import select
import statistics
import struct
import subprocess
import tempfile
import termios
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
PAUSE = 0.04
QUIET = 0.16  # Wait this long before the next key, so background work never overlaps it.
ENTER, ESC = b"\r", b"\x1b[27u"
CTRL_D, CTRL_U, CTRL_E, CTRL_Y, CTRL_W = b"\x04", b"\x15", b"\x05", b"\x19", b"\x17"

# name, keys to measure, keys that restore the state (not measured)
PICKER = [
    ("list: j", b"j", b""), ("list: k", b"k", b""),
    ("list: Ctrl+D preview", CTRL_D, CTRL_U),
    ("list: open item", ENTER, ESC),
]
DETAIL = [
    ("detail: back to list", ESC, ENTER),
    ("detail: j", b"j", b""), ("detail: w", b"w", b""), ("detail: }", b"}", b""),
    ("detail: Ctrl+D", CTRL_D, CTRL_U), ("detail: G", b"G", b"gg"), ("detail: gg", b"gg", b"G"),
    ("detail: ]] heading", b"]]", b""), ("detail: V", b"V", ESC), ("detail: Vjj", b"Vjj", ESC),
    ("detail: /search", b"/beta\r", b"gg"), ("detail: Ctrl+W wrap", CTRL_W, b""),
    ("detail: Yes note", CTRL_Y, b"xx"),
    ("detail: comment box", ENTER, b"\x1b[27uq"),
]
MOTIONS = DETAIL[1:10]  # Also run in bare Neovim, to show what Neovim itself costs.
NOTED = [
    ("notes: n", b"n", b""), ("notes: manage", b"m", ESC), ("notes: preview", b"p", ESC),
]
BOOKMARKS = [
    ("bookmarks: j", b"j", b""), ("bookmarks: view", ENTER, ESC),
    ("bookmarks: messages tab", b"2", b"1"),
]
BOOKMARK_VIEW = [("bookmarks: back", ESC, ENTER)]
BOOKMARK_MESSAGES = [("bookmarks: bookmark tab", b"1", b"2")]
# rich draws with render-markdown.nvim, plain with the built-in renderer, floor is bare Neovim.
PARTS = ["rich list", "rich detail", "plain list", "plain detail", "floor", "bookmarks"]


class Screen:
    def __init__(self, root, mode, state, rows, columns):
        environment = dict(os.environ, REX_BENCH_ROOT=str(root), REX_BENCH_MODE=mode, REX_BENCH_STATE=state,
                           XDG_STATE_HOME=state, TERM="xterm-256color",
                           COLORTERM="truecolor")
        if mode == "bookmarks":
            environment["XDG_DATA_HOME"] = state  # Never the user's own bookmarks.
        environment.pop("TMUX", None)
        environment.pop("NVIM", None)
        self.started = time.perf_counter()
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.execvpe("nvim", ["nvim", "--noplugin", "-u", "NONE", "-i", "NONE", "-n", "--cmd",
                                "set nomodeline noswapfile noundofile nobackup nowritebackup",
                                "-c", f"lua dofile({json.dumps(str(HERE / 'bench-boot.lua'))})"], environment)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))
        self.output = b""
        self.last = self.started
        self.settle(quiet=0.6)

    def settle(self, quiet=QUIET):
        """Read until nothing is drawn for `quiet` seconds. Return when the first burst ended."""
        last = answered = None
        while select.select([self.fd], [], [], quiet)[0]:
            try:
                data = os.read(self.fd, 1 << 20)
            except OSError:
                data = b""
            if not data:
                raise RuntimeError("Neovim exited early:\n" + self.output[-2000:].decode("utf-8", "replace"))
            now = time.perf_counter()
            if last is not None and answered is None and now - last > PAUSE:
                answered = last
            last = now
            self.output = (self.output + data)[-200000:]
            # Answer like a terminal with the kitty keyboard protocol, so Esc needs no timeout.
            for query, answer in ((b"\x1b[?u", b"\x1b[?0u"), (b"\x1b]11;?", b"\x1b]11;rgb:1616/1919/2222\x1b\\"),
                                  (b"\x1b[c", b"\x1b[?62;22c")):
                if query in data:
                    os.write(self.fd, answer)
        return answered or last

    def press(self, keys):
        begin = time.perf_counter()
        os.write(self.fd, keys)
        last = self.settle()
        return None if last is None else (last - begin) * 1000

    def close(self):
        os.close(self.fd)
        try:
            os.kill(self.pid, 9)
        except ProcessLookupError:
            pass
        os.waitpid(self.pid, 0)


def measure(root, part, samples, rows, columns):
    results = {}

    def run(screen, actions, each=b""):
        for name, keys, undo in actions:
            times = []
            for _ in range(samples):
                value = screen.press(keys)
                if value is not None:
                    times.append(value)
                if undo:
                    screen.press(undo)
            results[name] = times
            if each:
                screen.press(each)

    with tempfile.TemporaryDirectory(prefix="rex-bench-") as state:
        if part == "bookmarks":
            environment = dict(os.environ, XDG_STATE_HOME=state, XDG_DATA_HOME=state)
            for index in range(30):
                subprocess.run(["python3", str(root / "integrations" / "bookmark_store.py")], check=True,
                               env=environment, stdout=subprocess.DEVNULL, text=True,
                               input=json.dumps({"op": "create", "title": f"Bookmark {index}", "body": "Line\n" * 20}))
        screen = Screen(root, part, state, rows, columns)
        try:
            if part == "bookmarks":
                run(screen, BOOKMARKS)
                screen.press(ENTER)
                run(screen, BOOKMARK_VIEW)
                screen.press(ESC)
                screen.press(b"2")
                run(screen, BOOKMARK_MESSAGES)
            elif part.endswith("list"):
                run(screen, PICKER)
                screen.press(b"gg7j")  # A long reply.
                run(screen, [("list: open long item", ENTER, ESC)])
                screen.press(ENTER)
                run(screen, DETAIL[:1])
            else:
                if part != "floor":
                    screen.press(b"gg7j" + ENTER)
                run(screen, MOTIONS if part == "floor" else DETAIL[1:], each=b"gg")
                if part != "floor":
                    for _ in range(3):
                        screen.press(CTRL_Y + b"5j")
                    run(screen, NOTED)
        finally:
            screen.close()
    return {part + " · " + name: times for name, times in results.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=HERE.parent, help="checkout to measure")
    parser.add_argument("--part", action="append", choices=PARTS, help="measure only this part; repeatable")
    parser.add_argument("--samples", type=int, default=9)
    parser.add_argument("--rows", type=int, default=50)
    parser.add_argument("--columns", type=int, default=120)
    parser.add_argument("--save", type=Path, help="write all samples as JSON")
    parser.add_argument("--compare", type=Path, help="JSON from an earlier --save")
    options = parser.parse_args()
    # Each part mostly waits for silence, so the parts can share the machine.
    work = [(options.root.resolve(), part, options.samples, options.rows, options.columns) for part in options.part or PARTS]
    results = {}
    with multiprocessing.get_context("spawn").Pool(len(work)) as pool:
        for part in pool.starmap(measure, work, chunksize=1):
            results.update(part)
    if options.save:
        options.save.write_text(json.dumps(results, indent=1) + "\n")
    before = json.loads(options.compare.read_text()) if options.compare else {}
    print(f"{'milliseconds':40}{'median':>9}{'slowest':>9}" + (f"{'before':>9}{'speedup':>9}" if before else ""))
    for name, times in results.items():
        if not times:
            print(f"{name:40}{'no drawing':>18}")
            continue
        median = statistics.median(times)
        line = f"{name:40}{median:9.2f}{max(times):9.2f}"
        if before.get(name):
            old = statistics.median(before[name])
            line += f"{old:9.2f}{old / median:8.1f}x"
        print(line)


if __name__ == "__main__":
    main()
