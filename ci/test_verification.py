import json
import os
from pathlib import Path
import runpy
import threading
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import verification as v
import native_impact as native


class Evidence(unittest.TestCase):
    def test_mac_report_workflow_checks_current_head_and_base_on_edits(self):
        path = Path(__file__).resolve().parents[1] / ".github/workflows/native-mac-verification.yml"
        workflow = json.loads(subprocess.check_output([
            "ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))", path]))
        # Psych uses YAML 1.1 and may interpret the bare 'on' key as true.
        triggers = workflow.get("on", workflow.get("true"))
        self.assertTrue({"opened", "reopened", "synchronize", "edited", "ready_for_review"}
                        <= set(triggers["pull_request"]["types"]))
        self.assertEqual(workflow["permissions"], {"contents": "read"})
        checkout, check = workflow["jobs"]["evidence"]["steps"]
        self.assertIn("pull_request.head.sha", checkout["with"]["ref"])
        self.assertFalse(checkout["with"]["persist-credentials"])
        self.assertEqual(check["run"], "python3 -B ci/native_report.py")

    def test_only_current_complete_native_report_matches_the_plan(self):
        import native_report as report
        head, base, tree = "a" * 40, "b" * 40, "c" * 40
        plans = ({"app": ["ui-guards", "ui-selected"], "cli": ["contracts"]}, ["testA", "testB"])
        def format_for(scope):
            groups, methods = (v.MAC_LANES, []) if scope == "full" else plans
            return report.render(head, tree, base if scope != "full" else None, groups, methods,
                                 121, {"macos": "27.2.1", "arch": "arm64", "xcode": "Xcode 27.3\nBuild 1"},
                                 dict.fromkeys(groups, 23))
        focused = format_for("affected")
        full = format_for("full")
        skipped = report.no_changes(base, head)
        def body(section):
            return v.update_body("## Summary\n\n`$(false)`", section)
        for result, plan in [(full, plans), (focused, plans), (skipped, ({}, [])),
                             (full.replace("Local result, unsigned.", "```text\nmx-mac-v1 YQ== Yg==\n```"), plans)]:
            report.validate((body(result) + "\nReview notes").replace("\n", "\r\n"), head, tree, base, plan)
        for invalid in [
            "", full, body("Pending"), body(full) + body(full), body(focused + "\n" + skipped),
            f"{v.MAC_END}\n{v.MAC_BEGIN}\n{full}\n", body(full).replace(v.MAC_END, "note " + v.MAC_END),
            body(full.replace(head, base)) + f"\nCommit `{head}` still pending",
            body(focused.replace(base, head)) + f"\nBase `{base}`",
            body(full.replace(tree, head)), body(focused.replace("testA", "testC")),
            body(focused.replace("testB", "testA")), body(focused.replace("ui-guards, ui-selected, contracts", "none")),
            body(full.replace("Passed", "Failed")), body(full.replace("17 full", "1 full")),
            body(f"### Native Mac verification\n\nPassed 1 full stage\nCommit `{head}`"),
            body(skipped), body(full + f"\nCommit `{head}`"), body(full) + "\n### Native Mac verification",
        ]:
            with self.subTest(report=invalid), self.assertRaises(ValueError):
                report.validate(invalid, head, tree, base, plans)

    def test_impact_follows_shared_xctest_helpers_across_files(self):
        helper = "    func resizeWorkspace() {\n        resize()\n    }"
        sources = [helper, "    func useHelper() {\n        resizeWorkspace()\n    }",
                   "    func testA() {\n        useHelper()\n    }\n    func testB() { resizeWorkspace() }",
                   "    func testUnrelated() { unrelated() }"]
        changed = native.changed_methods(helper, [(2, 3)])
        self.assertEqual(native.test_callers(changed, sources), {"testA", "testB"})
        with self.assertRaisesRegex(ValueError, "Missing selected UI tests"):
            native.select(["macos/UITests/ShellUITests.swift"], {native.SMOKE, "testA"},
                          native.test_callers(changed, sources))
        folder = Path(__file__).resolve().parents[1] / "macos/UITests"
        callers = native.test_callers(changed, [p.read_text() for p in folder.rglob("*.swift")])
        self.assertIn("testNarrowTitleBarButtonsRemainClickableAfterClosingSheets", callers)
        self.assertGreaterEqual(len(callers), 8)

    def test_native_impact_covers_unedited_consumers(self):
        available = {native.SMOKE, "testSessionPullRequestsFixture", "testGitHubCLIAccountsFixture",
                     "testInlineDiagramsFixture", "testChatAppearanceChangesLayout", "testConsecutiveRepliesFixture"}
        groups, ui = native.select(["macos/Sources/Multplx/CompanionGitHubModels.swift",
                                    "macos/Sources/Multplx/ChatMarkdown.swift"], available, set())
        self.assertEqual(set(groups), {"app"})
        self.assertIn("swift-tests", groups["app"])
        self.assertEqual(set(ui), available)
        self.assertEqual(native.select(["docs/help.md"], available, set()), ({}, []))
        for asset in ("cli/Runtime/AGENTS.md", "cli/Runtime/.codex/hooks.json", "bin/mx-release-package.sh",
                      "bin/mx-session-start.sh"):
            self.assertEqual(native.select([asset], available, set()),
                             ({"cli": ["platform-package", "contracts"]}, []))
        groups, _ = native.select(["cli/Runtime/AGENTS.md", "crates/multplx-cli/src/launcher.rs"], available, set())
        self.assertEqual(groups["cli"], ["rust-selected", "platform-package", "contracts"])
        # Release profile and dependency changes also affect the embedded host,
        # which is compiled for a different macOS target than the standalone CLI.
        for manifest in ("Cargo.toml", "Cargo.lock"):
            with self.subTest(manifest=manifest):
                groups, _ = native.select([manifest], available, set())
                self.assertIn("mac-distribution", groups.get("host", []))
                self.assertIn("rust-selected", groups["cli"])
        self.assertIn("swift-tests", native.select(["new-shared-input"], available, set())[0]["app"])
        with self.assertRaises(ValueError):
            native.select(["macos/Sources/Multplx/ChatMarkdown.swift"], set(), set())
        with self.assertRaises(ValueError):
            native.select([], available, set())

    def test_chat_journeys_follow_production_changes(self):
        available = {native.SMOKE, "testConsecutiveRepliesFixture", "testOpenTaskBoardFixture",
                     "testChatActivityFollowsFixture", "testIndividualThreadDelegatesFixture",
                     "testAskInSideChatQuotesFixture", "testPromptSuggestionFollowsMainFixture"}
        for source, existing, expected in [
            ("ComposerPromptSuggestion", "testConsecutiveRepliesFixture", "testPromptSuggestionFollowsMainFixture"),
            ("ChatQueueComposer", "testConsecutiveRepliesFixture", "testChatActivityFollowsFixture"),
            ("AgentRailSubagents", "testOpenTaskBoardFixture", "testIndividualThreadDelegatesFixture"),
            ("ChatTranscript", "testConsecutiveRepliesFixture", "testAskInSideChatQuotesFixture"),
        ]:
            with self.subTest(source=source):
                _, ui = native.select([f"macos/Sources/Multplx/{source}.swift"], available, set())
                self.assertEqual(set(ui), {native.SMOKE, existing, expected})

    def test_reference_changes_cover_existing_chats_and_unsent_threads(self):
        expected = {native.SMOKE, "testConsecutiveRepliesFixture", "testThreadReferencesFixture",
                    "testIndividualThreadsStayIndependentFixture"}
        for source in ("ChatReference", "ChatReferenceView", "ComposerInvocation"):
            with self.subTest(source=source):
                _, ui = native.select([f"macos/Sources/Multplx/{source}.swift"], expected, set())
                self.assertEqual(set(ui), expected)

    def test_thread_sidebar_always_checks_avatar_drag_and_navigation(self):
        expected = {native.SMOKE, "testThreadReferencesFixture", "testIndividualThreadDelegatesFixture",
                    "testOpenTaskBoardFixture", "testActiveChatKeepsDraftFixture"}
        _, ui = native.select(["macos/Sources/Multplx/AgentThreadsSidebar.swift"],
                              expected | {"testSettingsSectionsFixture"}, set())
        self.assertEqual(set(ui), expected)

    def test_drafts_widget_covers_thread_relaunch_and_existing_queues(self):
        expected = {native.SMOKE, "testIndividualThreadsStayIndependentFixture",
                    "testWorkerQueueSteerFixture", "testTaskTileCornersFixture"}
        available = expected | {"testSettingsSectionsFixture", "testConsecutiveRepliesFixture"}
        _, ui = native.select(["macos/Sources/Multplx/DraftsQueuesWidget.swift"], available, set())
        self.assertEqual(set(ui), expected)

    def test_worker_previews_check_draft_recovery_model_choice_and_provider_readiness(self):
        expected = {native.SMOKE, "testActiveChatKeepsDraftFixture", "testOpenTaskBoardFixture",
                    "testIndividualThreadsStayIndependentFixture", "testWorkerModelAndEffortFixture",
                    "testConnectProvidersFixture"}
        _, ui = native.select(["macos/Sources/Multplx/WorkerThread.swift"], expected, set())
        self.assertEqual(set(ui), expected)

    def test_pointer_changes_cover_the_affected_controls_without_test_edits(self):
        header = {"testChatKeepsItsNavigationFixture", "testLightSystemKeepsLightHeaderFixture"}
        menu = {"testMenuBarActivityAndReopenFixture", "testMenuBarActivityStaysFixture"}
        previews = {"testInlineDiagramsFixture"}
        available = {native.SMOKE} | header | menu | previews
        for source, expected in (("WorkspaceToolbar", header), ("StatusPopupWindow", menu),
                                 ("AstraPointerHover", header | previews)):
            with self.subTest(source=source):
                _, ui = native.select([f"macos/Sources/Multplx/{source}.swift"], available, set())
                self.assertEqual(set(ui), {native.SMOKE} | expected)

    def test_changed_xctest_and_exact_result(self):
        text = "    func testA() {\n        check()\n    }\n    func testB() {\n    }"
        self.assertEqual(native.changed_methods(text, [(2, 3)]), {"testA"})
        here = Path(__file__).resolve().parents[1]
        harness = here / "macos/check-ui-results.py"
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.json"
            for status in ["Passed", "Failed", "Skipped"]:
                path.write_text(json.dumps(dict(testNodes=[dict(nodeType="Test Case", result=status,
                                                                name=native.SMOKE + "()")])))
                result = subprocess.run([os.sys.executable, harness, "--check-selected", native.SMOKE, path],
                                        capture_output=True)
                self.assertEqual(result.returncode == 0, status == "Passed")
            for names in ["", "testUnknown", native.SMOKE + "," + native.SMOKE]:
                self.assertNotEqual(subprocess.run([os.sys.executable, harness, "--selected", names],
                                                   capture_output=True).returncode, 0)

    def test_mac_workers_overlap_and_any_failure_blocks_publication(self):
        api = runpy.run_path(str(Path(__file__).with_name("mac-evidence")))
        verify = api["parallel_checks"]
        barrier = threading.Barrier(3, timeout=10)

        def run(root, head, lane, jobs):
            barrier.wait()
            if lane == "host" and head == "broken":
                raise RuntimeError("fixture failure")
            return jobs

        with tempfile.TemporaryDirectory() as temp, patch.dict(verify.__globals__, verify_lane=run):
            root = Path(temp) / "private"
            self.assertEqual(verify(root, "ok", 14), {"app": 3, "host": 3, "cli": 3})
            with self.assertRaisesRegex(RuntimeError, "fixture failure"):
                verify(root, "broken", 14)

    def test_evidence_preserves_review_text(self):
        body = v.update_body("An existing description", "first") + "\nReview notes"
        replacement = v.update_body(body, "new result")
        self.assertTrue(replacement.startswith("An existing description\n"))
        self.assertTrue(replacement.endswith("\nReview notes"))
        self.assertNotIn("first", replacement)
        self.assertEqual(v.update_body(replacement, "new result"), replacement)
        with self.assertRaises(ValueError):
            v.update_body(body + body, "invalid")

    def test_filters(self):
        ui = ["macos/Sources/App/Views.swift", "docs/mac-app.md"]
        self.assertEqual(v.affected(ui), dict(rust=False, portable=False, swift=True))
        self.assertEqual(v.affected(ui + ["macos/Runtime/AGENTS.md"]), dict(rust=True, portable=False, swift=True))
        for extra in ["Cargo.lock", "macos/Package.swift", "new-file", ".github/workflows/ci.yml"]:
            self.assertTrue(all(v.affected(ui + [extra]).values()))
            self.assertTrue(all(v.affected([extra]).values()))
        self.assertTrue(all(v.affected([]).values()))

    def test_production_changes_without_test_edits(self):
        self.assertTrue(all(v.affected(["crates/multplx-host/src/tools/scope.rs"]).values()))
        self.assertTrue(v.affected(["macos/Runtime/AGENTS.md"])["rust"])
        self.assertTrue(v.affected(["macos/Sources/Multplx/ChatMarkdown.swift"])["swift"])
        self.assertTrue(all(v.affected(["crates/old.rs", "docs/new.md"]).values()))
        self.assertFalse(any(v.affected(["docs/mac-app.md"]).values()))

    def test_only_manual_tests_allocate_macs(self):
        pr = dict(head=dict(sha="head", repo=dict(full_name=v.REPO)), base=dict(sha="base", ref="main"))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            payload = root / "event"
            output = root / "output"
            payload.write_text(json.dumps(dict(number=42, pull_request=pr, before="base", after="merge")))
            for event in ("pull_request", "push", "workflow_dispatch"):
                output.write_text("")
                env = dict(GITHUB_EVENT_NAME=event, GITHUB_SHA="merge", GITHUB_REPOSITORY=v.REPO,
                           GITHUB_EVENT_PATH=str(payload), GITHUB_OUTPUT=str(output))
                with patch.dict(os.environ, env, clear=True), patch.object(v, "api", return_value=[]), \
                        patch.object(v, "git", side_effect=["tree", "base head", "merge"]), \
                        patch.object(subprocess, "check_output", return_value="macos/Package.swift\0"):
                    v.plan()
                plan = dict(line.split("=", 1) for line in output.read_text().splitlines())
                expected = ["ubuntu-latest"]
                if event == "workflow_dispatch":
                    expected.append("macos-latest")
                self.assertEqual(json.loads(plan["hosts"]), expected)
                self.assertEqual(plan["swift"], "true")
                self.assertEqual(plan["reuse"], "false")

    def test_base_move_runs_every_linux_lane_without_a_reuse_label(self):
        pr = dict(head=dict(sha="head", repo=dict(full_name=v.REPO)), base=dict(sha="base", ref="main"))
        with tempfile.TemporaryDirectory() as directory:
            payload, output = Path(directory) / "event", Path(directory) / "output"
            payload.write_text(json.dumps(dict(number=42, pull_request=pr)))
            env = dict(GITHUB_EVENT_NAME="pull_request", GITHUB_SHA="merge", GITHUB_REPOSITORY=v.REPO,
                       GITHUB_EVENT_PATH=str(payload), GITHUB_OUTPUT=str(output))
            with patch.dict(os.environ, env, clear=True):
                with patch.object(v, "git", side_effect=["tree", "newbase head", "merge"]):
                    v.plan()
                result = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertTrue(all(result[key] == "true" for key in ("rust", "portable", "swift")))
                self.assertFalse(result["label"].startswith("Verified PR "))
                with patch.object(v, "git", side_effect=["tree", "base unrelated", "merge"]):
                    with self.assertRaises(ValueError):
                        v.plan()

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
