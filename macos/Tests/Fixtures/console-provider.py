#!/usr/bin/python3
"""Synthetic provider attached through the native app's tmux console path."""

import json
import os
from pathlib import Path
import signal
import sys


root = Path(os.environ["MX_TEST_CHAT_ROOT"])
enabled = os.environ.get("MX_TEST_CONSOLE_FIXTURE") == "1"
command = sys.argv[3] if len(sys.argv) > 3 else ""
if sys.argv[2:3] == [str(root / "worker-slash.sock")]:
    pane = sys.argv[sys.argv.index("-t") + 1]
    marker = "❯" if pane == "%101" else "›"
    rule = "─" * 42
    path = root / f"worker-slash-{pane}.txt"
    draft = path.read_text() if path.is_file() else ""
    if command == "display-message":
        print(f"{pane} 0 0 {2 + len(draft)} {2 if draft else 1}")
    elif command == "capture-pane":
        if "-e" in sys.argv:
            print(f"{marker} \033[2mTry a task\033[0m")
        elif draft:
            print(f"{marker} {draft}  Choose an option\n{rule}\n{marker} {draft}\n{rule}")
        else:
            print(f"{rule}\n{marker} Try a task\n{rule}")
    elif command == "send-keys":
        if sys.argv[-1] == "Enter":
            with (root / "calls.jsonl").open("a", encoding="utf-8") as stream:
                stream.write(json.dumps({"method": "worker-slash", "pane": pane, "command": draft}) + "\n")
            path.write_text("")
        else:
            path.write_text(draft + sys.argv[-1])
    elif command == "attach-session":
        print(f"{rule}\r\n{marker} Try a task\r\n{rule}", flush=True)
        signal.pause()
    else:
        sys.exit(1)
    sys.exit(0)

if command == "has-session":
    sys.exit(0 if enabled else 1)
if command != "attach-session" or not enabled:
    sys.exit(1)

trace = root / "console-size.txt"
trace.write_text("", encoding="utf-8")


def repaint(*_):
    columns, rows = os.get_terminal_size()
    text = "LEFT EDGE".ljust(max(9, columns - 10), "─") + "RIGHT EDGE"
    lines = [
        text,
        "",
        "\033[1mWorkspace assistant\033[0m",
        f"\033[38;5;8m  Feature branch  ·  {columns} columns × {rows} rows\033[0m",
        "",
        "\033[96m›\033[0m Check the console layout and review the pending changes.",
        "",
        "\033[2m• Reading the workspace and checking the terminal size.\033[0m",
        "  \033[32m+ Console fills the available space.\033[0m",
        "  \033[31m- Hard-coded terminal background removed.\033[0m",
        "  \033[38;2;117;124;138mProvider output includes muted RGB text.\033[0m",
        "  \033[1;33mReview needed\033[0m  Run the focused checks before publishing.",
        "",
        "\033[96m›\033[0m ",
    ]
    print("\033[2J\033[H" + "\r\n".join(lines), end="", flush=True)
    appearance = "dark" if os.environ.get("COLORFGBG") == "15;0" else "light"
    with trace.open("a", encoding="utf-8") as evidence:
        evidence.write(f"{columns} {rows} {appearance}\n")


signal.signal(signal.SIGWINCH, repaint)
repaint()
for line in sys.stdin:
    if line.strip() == "quit":
        break
