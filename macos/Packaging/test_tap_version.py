"""Check signed metadata inputs with local synthetic Git history and no builds."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from seal import tap_version


class TapVersionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.lab = Path(temp.name)
        self.root = self.lab / "source"
        self.root.mkdir()
        isolated = patch.dict(os.environ, {
            "PATH": os.environ["PATH"], "HOME": temp.name, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_TERMINAL_PROMPT": "0",
        }, clear=True)
        isolated.start()
        self.addCleanup(isolated.stop)
        self.git("init", "-q", "-b", "main")
        self.git("commit", "--allow-empty", "-qm", "first")
        self.git("remote", "add", "origin", "https://github.com/KashyapTan/Multplx.git")
        project = patch("seal.PROJECT_ROOT_COMMIT", self.git("rev-parse", "HEAD"))
        project.start()
        self.addCleanup(project.stop)

    def git(self, *args):
        return subprocess.check_output([
            "git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            *args], cwd=self.root, text=True).strip()

    def test_detached_main_and_merged_side_branch(self):
        self.git("checkout", "-qb", "feature")
        self.git("commit", "--allow-empty", "-qm", "feature")
        self.git("checkout", "-q", "main")
        self.git("merge", "--no-ff", "-qm", "merge", "feature")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.assertEqual(tap_version(self.root), "2")
        self.git("checkout", "-q", "--detach", "HEAD^1")
        self.assertEqual(tap_version(self.root), "1")
        self.git("checkout", "-q", "--detach", "feature")
        self.assertIsNone(tap_version(self.root))

    def test_detached_without_main_needs_matching_publication_tag(self):
        head = self.git("rev-parse", "HEAD")
        self.git("checkout", "-q", "--detach")
        self.git("branch", "-D", "main")
        self.assertIsNone(tap_version(self.root))
        self.git("tag", "brew-" + head)
        self.assertEqual(tap_version(self.root), "1")

    def test_unrelated_history_and_fork_are_not_comparable(self):
        with patch("seal.PROJECT_ROOT_COMMIT", "0" * 40):
            self.assertIsNone(tap_version(self.root))
        self.git("remote", "set-url", "origin", "https://github.com/other/Multplx.git")
        self.assertIsNone(tap_version(self.root))

    def test_archive_unborn_shallow_and_dirty_builds_are_unknown(self):
        archive = self.lab / "archive"
        archive.mkdir()
        self.assertIsNone(tap_version(archive))
        subprocess.run(["git", "init", "-q", "-b", "main", str(archive)], check=True)
        self.assertIsNone(tap_version(archive))
        shallow = self.lab / "shallow"
        self.git("clone", "-q", "--depth=1", self.root.as_uri(), str(shallow))
        self.assertIsNone(tap_version(shallow))
        self.assertEqual(tap_version(self.root), "1")
        (self.root / "local").write_text("modified")
        self.assertIsNone(tap_version(self.root))
        self.git("add", "local")
        self.assertIsNone(tap_version(self.root))


if __name__ == "__main__":
    unittest.main()
