"""Drive a launcher prompt and collect both the full terminal output and exit status."""

import errno
import os
import select
import sys
import time


def exchange(pid, fd, prompts, reply, expected_exit, timeout):
    deadline = time.monotonic() + timeout
    capture = b""
    answered = eof = False
    status = None
    try:
        # A child can exit while the PTY still has unread bytes. Conversely,
        # closing the slave doesn't mean the child has finished exiting.
        while not eof or status is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"PTY deadline waiting for {prompts}: {capture[-2000:]!r}")
            if select.select([] if eof else [fd], [], [], min(remaining, 0.05))[0]:
                try:
                    chunk = os.read(fd, 65536)
                except OSError as error:
                    # Linux signals a closed PTY slave with EIO instead of EOF.
                    if sys.platform != "linux" or error.errno != errno.EIO:
                        raise
                    chunk = b""
                eof = not chunk
                capture += chunk
                if not answered and any(prompt in capture for prompt in prompts):
                    os.write(fd, reply)
                    answered = True
            if status is None:
                child, result = os.waitpid(pid, os.WNOHANG)
                if child:
                    status = result

        assert os.waitstatus_to_exitcode(status) == expected_exit, capture[-2000:]
        assert answered, capture[-2000:]
        return capture
    finally:
        os.close(fd)
        if status is None:
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass
            os.waitpid(pid, 0)
