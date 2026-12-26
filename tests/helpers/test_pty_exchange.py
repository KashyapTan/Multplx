"""Exercise terminal ordering without scheduler delays or live process IDs."""

import errno
import os
import sys
import unittest
from unittest.mock import DEFAULT, call, patch

import pty_exchange as pty


class ExchangeTests(unittest.TestCase):
    def setUp(self):
        mocks = patch.multiple(pty, os=DEFAULT, select=DEFAULT,
                               time=DEFAULT, sys=DEFAULT)
        self.addCleanup(mocks.stop)
        self.child = mocks.start()["os"]
        self.child.WNOHANG = os.WNOHANG
        self.child.waitstatus_to_exitcode = os.waitstatus_to_exitcode
        pty.sys.platform = "linux"
        pty.sys.exc_info.side_effect = sys.exc_info
        pty.time.monotonic.return_value = 0
        pty.select.select.side_effect = lambda read, *_: (read, [], [])

    def exchange(self, chunks, statuses):
        self.child.read.side_effect = chunks
        self.child.waitpid.side_effect = statuses
        return pty.exchange(10, 7, (b"[y/N]",), b"n\n", expected_exit=2, timeout=20)

    def tearDown(self):
        self.child.close.assert_called_once_with(7)

    def test_exit_leaves_final_output_queued(self):
        data = self.exchange([b"[y/N]", b"cancel", b"led", b""], [(10, 2 << 8)])
        self.assertEqual(data, b"[y/N]cancelled")
        self.child.write.assert_called_once_with(7, b"n\n")
        self.child.kill.assert_not_called()

    def test_submitted_task_receipt_is_drained_without_more_input(self):
        self.child.read.side_effect = [b"finished ", b"request_id", b""]
        self.child.waitpid.side_effect = [(10, 0)]
        data = pty.exchange(10, 7, expected_exit=0, timeout=30)
        self.assertIn(b"request_id", data)
        self.child.write.assert_not_called()
        self.child.kill.assert_not_called()

    def test_linux_hangup_before_exit(self):
        data = self.exchange([b"[y/N]", OSError(errno.EIO, "hangup")],
                             [(0, 0), (0, 0), (10, 2 << 8)])
        self.assertEqual(data, b"[y/N]")
        self.child.kill.assert_not_called()

    def test_darwin_read_error_after_reap(self):
        pty.sys.platform = "darwin"
        with self.assertRaisesRegex(OSError, "read"):
            self.exchange([b"[y/N]", OSError(errno.EIO, "read")], [(10, 2 << 8)])
        self.child.kill.assert_not_called()

    def test_linux_hangup_before_exit_still_checks_status(self):
        with self.assertRaises(AssertionError):
            self.exchange([b"[y/N]", OSError(errno.EIO, "hangup")],
                          [(0, 0), (0, 0), (10, 17 << 8)])
        self.child.kill.assert_not_called()

    def test_read_error_survives_bad_close_and_reaps_child(self):
        self.child.close.side_effect = OSError(errno.EBADF, "close")
        with self.assertRaisesRegex(OSError, "read"):
            self.exchange([OSError(errno.EBADF, "read")], [(0, 0), (10, 9)])
        self.child.kill.assert_called_once_with(10, 9)
        self.assertEqual(self.child.waitpid.call_args_list[-1], call(10, 0))

    def test_timeout_after_reap_does_not_signal(self):
        pty.time.monotonic.side_effect = [0, 1, 20]
        with self.assertRaisesRegex(AssertionError, "deadline"):
            self.exchange([b"[y/N]"], [(10, 2 << 8)])
        self.child.kill.assert_not_called()

    def test_already_gone_child_is_never_signalled(self):
        with self.assertRaises(ChildProcessError):
            self.exchange([b"[y/N]"], [ChildProcessError(), ChildProcessError()])
        self.child.kill.assert_not_called()


if __name__ == "__main__":
    unittest.main()
