#!/usr/bin/python3
"""Synthetic provider attached through the native app's tmux console path."""

import os
from pathlib import Path
import signal
import sys


root = Path(os.environ["MX_TEST_CHAT_ROOT"])
enabled = (root / "console-fixture").exists()
command = sys.argv[3] if len(sys.argv) > 3 else ""
if command == "has-session":
    sys.exit(0 if enabled else 1)
if command != "attach-session" or not enabled:
    sys.exit(1)


def repaint(*_):
    columns, rows = os.get_terminal_size()
    with (root / "console-size.txt").open("a", encoding="utf-8") as evidence:
        evidence.write(f"{columns} {rows}\n")
    text = "LEFT EDGE".ljust(max(9, columns - 10), "─") + "RIGHT EDGE"
    print(f"\033[2J\033[H{text}\r\nFixture console · {columns} columns × {rows} rows", end="", flush=True)


signal.signal(signal.SIGWINCH, repaint)
repaint()
for line in sys.stdin:
    if line.strip() == "quit":
        break
