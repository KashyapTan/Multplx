"""Drive a launcher prompt and collect both the full terminal output and exit status."""

from contextlib import suppress
import errno
import os
import select
import sys
import time


def exchange(pid, fd, prompts=(), reply=None, *, expected_exit, timeout):
    deadline = time.monotonic() + timeout
    capture = b""
    answered = not prompts
    eof = False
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

        code = os.waitstatus_to_exitcode(status)
        if code != expected_exit:
            raise AssertionError(f"Expected exit {expected_exit}, got {code}: {capture[-2000:]!r}")
        if not answered:
            raise AssertionError(f"Missing prompt {prompts}: {capture[-2000:]!r}")
        return capture
    finally:
        failed = sys.exc_info()[0] is not None
        try:
            os.close(fd)
        except OSError:
            if not failed:
                raise
        finally:
            # Only signal a child that is still ours and still running.
            if status is None:
                with suppress(ChildProcessError):
                    if not os.waitpid(pid, os.WNOHANG)[0]:
                        with suppress(ProcessLookupError):
                            os.kill(pid, 9)
                        os.waitpid(pid, 0)
