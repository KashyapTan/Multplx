import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import verification as v


class Evidence(unittest.TestCase):
    def test_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            key = str(Path(directory) / "fixture")
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
            allowed = "multplx-mac " + Path(key + ".pub").read_text()
            tools = dict(swift="6", xcode="26", macos="26", arch="arm64")
            data = v.receipt("tree", "head", tools)
            row = v.sign(data, key)
            for body, keys, tree, head, expected in [
                ("intro\n" + row, allowed, "tree", "head", True),
                (row, "", "tree", "head", False),
                (row, allowed, "other", "head", False),
                (row, allowed, "tree", "other", False),
                (row + "\n" + row, allowed, "tree", "head", False),
                ("mx-mac-v1 invalid invalid", allowed, "tree", "head", False),
                (v.sign(data.replace(b"swift-tests", b"skipped"), key), allowed, "tree", "head", False),
            ]:
                self.assertEqual(v.valid_mac(body, keys, tree, head), expected)
            with patch("time.time", return_value=json.loads(data)["created"] + 86401):
                self.assertFalse(v.valid_mac(row, allowed, "tree", "head"))

    @patch.dict(os.environ, GITHUB_SHA="merge")
    @patch.object(v, "git", return_value="merge")
    def test_reuse(self, _):
        event = dict(before="base", after="merge")
        pr = dict(number=42, merged_at="2026-01-02", merge_commit_sha="merge",
                  base=dict(sha="base", ref="main"), head=dict(sha="head", repo=dict(full_name=v.REPO)))
        run = dict(id=8, head_sha="head", event="pull_request", path=".github/workflows/ci.yml",
                   head_repository=dict(full_name=v.REPO), conclusion="success", status="completed",
                   updated_at="2026-01-01")
        label = "Verified PR " + v.proof(42, "tree", "base", "head", "")
        job = dict(name=label, conclusion="success")

        def check(change=event, pulls=None, workflow=run, gate=job, tree="tree", keys=""):
            with patch.object(v, "api", side_effect=[[pr] if pulls is None else pulls,
                                                   dict(workflow_runs=[workflow]), dict(jobs=[gate])]):
                return v.reusable(change, tree, ["base", "head"], keys)

        self.assertTrue(check())
        self.assertFalse(check(dict(event, forced=True)))
        self.assertFalse(check(dict(event, before="older")))
        self.assertFalse(check(pulls=[]))
        self.assertFalse(check(tree="different"))
        self.assertFalse(check(keys="rotated"))
        self.assertFalse(check(workflow=dict(run, head_repository=dict(full_name="fork/repo"))))
        self.assertFalse(check(workflow=dict(run, conclusion="cancelled")))
        self.assertFalse(check(workflow=dict(run, updated_at="2026-01-03")))
        self.assertFalse(check(gate=dict(job, conclusion="skipped")))


if __name__ == "__main__":
    unittest.main()
