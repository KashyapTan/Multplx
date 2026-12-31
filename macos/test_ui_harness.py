"""Run without an app, a developer account or an interactive login."""
from contextlib import contextmanager
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import uuid


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).parent / path)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


results = module("results", "check-ui-results.py")
fixtures = module("fixtures", "Tests/Fixtures/native_ui.py")


class SelectionTests(unittest.TestCase):
    def test_all_shards_match_the_filter_and_scheme(self):
        root = Path(__file__).parent
        inventory = results.inventory(root / "UITests")
        for suite, names in results.shards(inventory).items():
            tests = [{"nodeType": "Test Case", "result": "Passed", "name": name} for name in names]
            tree = [{"nodeType": "Test Suite", "children": tests}]
            results.verify(suite, names, tree)
            for altered in (tests[1:], tests + tests[:1], tests[1:] + tests[1:2],
                            tests[1:] + [dict(tests[0], result="Skipped")],
                            tests[1:] + [dict(tests[0], result="Failed")]):
                with self.assertRaises(ValueError):
                    results.verify(suite, names, altered)
        self.assertIn("testSteerGuidesMainInPlaceAndPreservesItsExistingQueue()", inventory["chat"])
        self.assertIn("testPackagedRuntimeOpensChatAndWorkspace()", inventory["workspace"])
        self.assertIn("testCancelQuitThenQuitAndStopAndRelaunchDoesNotReplay()", inventory["workspace"])
        project = (root / "MultplxUITests.xcodeproj/project.pbxproj").read_text()
        for source in (root / "UITests").rglob("*.swift"):
            self.assertIn(f"path = {source.name};", project)

    def test_selectors_partition_all_workspace_methods_including_future_additions(self):
        for event in (None, "pull_request", "push", "other"):
            with self.subTest(event=event), patch.dict(os.environ):
                if event is None:
                    os.environ.pop("GITHUB_EVENT_NAME", None)
                else:
                    os.environ["GITHUB_EVENT_NAME"] = event
                self.check_partition()

    def check_partition(self):
        suites = results.inventory(Path(__file__).parent / "UITests")
        for count in range(3):
            if count:
                suites["workspace"].append(f"testNewCase{count}()")
            parts = results.shards(suites)
            self.assertEqual(set(parts), {"workspace-1", "workspace-2", "chat"})
            self.assertEqual(parts["chat"], suites["chat"])
            self.assertCountEqual(parts["workspace-1"] + parts["workspace-2"], suites["workspace"])
            self.assertFalse(set(parts["workspace-1"]) & set(parts["workspace-2"]))
            self.assertEqual(parts, results.shards(dict(suites, workspace=suites["workspace"][::-1])))
            prefix = "MultplxUITests/MultplxUITests/"
            names = {prefix + method[:-2] for method in suites["workspace"]}
            selected = list(results.selectors(parts, "workspace-1"))
            skipped = list(results.selectors(parts, "workspace-2"))
            self.assertEqual(skipped.pop(0), "-skip-testing:MultplxUITests/ChatUITests")
            self.assertEqual(selected, ["-only-testing:" + prefix + name[:-2] for name in parts["workspace-1"]])
            self.assertEqual(skipped, ["-skip-testing:" + prefix + name[:-2] for name in parts["workspace-1"]])
            self.assertEqual(names - {item.split(":", 1)[1] for item in skipped},
                             {prefix + name[:-2] for name in parts["workspace-2"]})
        with self.assertRaises(ValueError):
            results.shards(dict(suites, workspace=["testOnlyOne()"]))

    def test_wrong_owner_duplicated_or_suppressed_test_invalidates_inventory(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "a.swift").write_text("class ChatUITests { func testA() {} }")
            (folder / "b.swift").write_text("class MultplxUITests { func testB() {} }")
            for mutation in ("class Other { func testExtra() {} }",
                             "extension ChatUITests { func testB() {} }",
                             "extension MultplxUITests { func testX() { throw XCTSkip() } }"):
                (folder / "another.swift").write_text(mutation)
                with self.assertRaises(ValueError):
                    results.inventory(folder)


class FixturesTests(unittest.TestCase):
    def test_bulk_review_changes_one_source_and_preserves_the_workspace(self):
        with self.isolated() as (lab, root, url):
            lab.request(url + "bulk-skills")
            skills = root / "user/.codex/skills"
            self.assertEqual(len(list(skills.glob("*/SKILL.md"))), 32)
            lab.request(url + "revise-skill")
            self.assertEqual(list(skills.glob("*/references/revision.md")),
                             [skills / "annual-report/references/revision.md"])
            self.assertEqual(list((root / "Workspace").iterdir()), [])
            lab.verify()

    @contextmanager
    def isolated(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            peer = base / "codex"
            peer.write_bytes(b"inert")
            lab = fixtures.Fixture(base, peer)
            name = "mx-ui-" + str(uuid.uuid4()).upper()
            yield lab, base / name, f"/{lab.token}/{name}/"

    def test_paths_capability_and_controls(self):
        with self.isolated() as (lab, root, url):
            for bad in (url + "events", url + "../start", url.replace(lab.token, "1") + "start"):
                with self.assertRaises(ValueError):
                    lab.request(bad)
            lab.request(url + "start")
            workspace = root / "Workspace"
            self.assertFalse(workspace.is_symlink())
            self.assertEqual(workspace.stat().st_mode & 0o777, 0o700)
            self.assertEqual(list(workspace.iterdir()), [])
            controls = root / ".host-e2e"
            self.assertEqual(controls.stat().st_mode & 0o777, 0o700)
            self.assertEqual((controls / "codex").read_bytes(), b"inert")
            self.assertEqual(lab.request(url + "events"), [])
            with self.assertRaises(ValueError):
                lab.request(url + "start")
            lab.request(url + "finish-wait")
            self.assertTrue((controls / "finish-wait").exists())
            (controls / "events").write_bytes(b'{"event":"input"}\n{"event":')
            self.assertEqual(lab.request(url + "events"), [{"event": "input"}])
            (controls / "events").unlink()
            (controls / "events").symlink_to(lab.peer)
            with self.assertRaises(ValueError):
                lab.request(url + "events")
            lab.verify()

    def test_previews_use_local_files_and_a_peer_receipt_without_host_state(self):
        with self.isolated() as (lab, root, url):
            lab.request(url + "previews")
            controls = root / ".host-e2e"
            scripts = json.loads((controls / "delegations").read_text())
            links = scripts["Show the release files."][0]["text"]
            self.assertEqual((controls / "preview-artifact").read_text(), links)
            self.assertEqual(scripts["Share the file receipt."][0]["text"], "investigate")
            self.assertTrue((controls / "finish-leaf").is_file())
            reports = root / "user" / "Local reports"
            self.assertEqual(reports.stat().st_mode & 0o777, 0o700)
            self.assertEqual({p.name for p in reports.iterdir()}, {"Status board.html", "Notes.txt", "Plan.md"})
            self.assertIn((reports / "Status board.html").as_uri(), links)
            planner = scripts["Prepare the release review."][0]["text"]
            self.assertIn((reports / "Plan.md").as_uri(), planner)
            encoded = (reports / "Plan.md").as_uri().removeprefix("file://")
            self.assertIn(f"[Plan]({encoded})", links)
            self.assertIn(f"[Notes](sandbox:{encoded.removesuffix('Plan.md')}Notes.txt)", links)
            self.assertIn("[Notes](Notes.txt)", (reports / "Plan.md").read_text())
            self.assertIn("Missing.txt", links)
            self.assertEqual(list((root / "Workspace").iterdir()), [])
            self.assertEqual(lab.request(url + "events"), [])
            lab.verify()

    def test_chat_delegates_to_named_workers_without_precreating_tasks(self):
        with self.isolated() as (lab, root, url):
            lab.port = 43210
            lab.request(url + "start")
            scripts = json.loads((root / ".host-e2e/delegations").read_text())
            self.assertEqual(scripts["Ask Writer to review the local preview."][0]["text"],
                             "fixture project http://127.0.0.1:43210/")
            self.assertEqual(scripts["Ask Writer to write a memo."], [
                {"id": "writer", "name": "Writer", "role": "researcher", "text": "private note"}
            ])
            self.assertEqual(scripts["Ask Writer review to write a memo."], [
                {"id": "writer-review", "name": "Writer review", "role": "researcher", "text": "private note"}
            ])
            for name in ("First", "Second"):
                self.assertEqual(scripts[f"Ask {name} to check store-web permissions."], [
                    {"id": name.lower(), "name": name, "role": "implementer", "text": "permission",
                     "project_id": {"name": "store-web"}}
                ])
            self.assertEqual(list((root / "Workspace").iterdir()), [])
            self.assertEqual(lab.request(url + "events"), [])
            lab.verify()

    def test_qualified_route_delegates_without_an_explicit_model(self):
        with self.isolated() as (lab, root, url):
            lab.request(url + "routing")
            controls = root / ".host-e2e"
            self.assertTrue((controls / "preferences").is_file())
            self.assertEqual(json.loads((controls / "delegations").read_text()), {
                "Use Codex for compact for task A.": [
                    {"id": "a", "name": "Task A", "role": "researcher", "text": "Investigate A"}
                ]
            })
            self.assertEqual(list((root / "Workspace").iterdir()), [])
            lab.verify()

    def test_provider_discovery_rejects_a_substituted_peer_before_marking(self):
        with self.isolated() as (lab, root, url):
            lab.peer.with_name("claude").symlink_to(lab.peer)
            with self.assertRaisesRegex(ValueError, "Missing controlled provider peer"):
                lab.request(url + "providers")
            self.assertEqual(list((root / ".host-e2e").glob("discover-*")), [])

    def test_provider_discovery_is_confined_to_the_review_workspace(self):
        with self.isolated() as (lab, root, url):
            for name in ("claude", "cursor-agent"):
                source = lab.peer.with_name(name)
                source.write_bytes(b"inert-" + name.encode())
                source.chmod(0o700)
            lab.request(url + "providers")
            other = lab.base / ("mx-ui-" + str(uuid.uuid4()).upper())
            lab.request(f"/{lab.token}/{other.name}/start")
            for name in ("codex", "claude", "cursor"):
                marker = ".host-e2e/discover-" + name
                self.assertEqual((root / marker).stat().st_mode & 0o777, 0o600)
                self.assertFalse((other / marker).exists())
                executable = "cursor-agent" if name == "cursor" else name
                peer = root / ".host-e2e" / executable
                self.assertEqual(peer.stat().st_mode & 0o777, 0o700)
                self.assertEqual(peer.read_bytes(), lab.peer.with_name(executable).read_bytes())
            self.assertEqual(list((root / "Workspace").iterdir()), [])
            self.assertEqual(lab.request(url + "events"), [])
            lab.verify()

    def test_first_use_and_signed_out_login_controls_are_isolated(self):
        with self.isolated() as (lab, fresh, first):
            retry = lab.base / ("mx-ui-" + str(uuid.uuid4()).upper())
            second = f"/{lab.token}/{retry.name}/"
            lab.request(first + "start")
            lab.request(second + "signed-out")
            for case, path in [(fresh, first), (retry, second)]:
                self.assertEqual(list((case / "Workspace").iterdir()), [])
                self.assertEqual(lab.request(path + "events"), [])
                self.assertFalse((case / ".host-e2e/finish-login").exists())
                self.assertFalse((case / "user/.codex/auth.json").exists())
                self.assertNotEqual((case / "poison/codex").read_bytes(), lab.peer.read_bytes())
                self.assertEqual((case / ".host-e2e/codex").read_bytes(), lab.peer.read_bytes())
            self.assertFalse((fresh / ".host-e2e/signed-out").exists())
            self.assertTrue((retry / ".host-e2e/signed-out").exists())
            lab.request(second + "finish-login")
            self.assertTrue((retry / ".host-e2e/finish-login").exists())
            self.assertFalse((fresh / ".host-e2e/finish-login").exists())
            with self.assertRaises(FileExistsError):
                lab.request(second + "finish-login")
            lab.verify()

    def test_model_catalog_only_changes_for_the_selected_profile(self):
        with self.isolated() as (lab, root, url):
            other = lab.base / ("mx-ui-" + str(uuid.uuid4()).upper())
            lab.request(f"/{lab.token}/{other.name}/start")
            lab.request(url + "preferences")
            self.assertTrue((root / ".host-e2e/preferences").is_file())
            self.assertFalse((other / ".host-e2e/preferences").exists())
            self.assertEqual(list((root / "Workspace").iterdir()), [])
            lab.verify()

    def test_discovery_and_recovery_only_affect_the_requested_workspace(self):
        with self.isolated() as (lab, root, url):
            other = lab.base / ("mx-ui-" + str(uuid.uuid4()).upper())
            lab.request(f"/{lab.token}/{other.name}/start")
            lab.request(url + "enterprise")
            for flag in ("discover-codex", "offline", "restore"):
                self.assertFalse((root / ".host-e2e" / flag).exists())
                lab.request(url + flag)
                with self.assertRaises(FileExistsError):
                    lab.request(url + flag)
            for flag in ("enterprise", "discover-codex", "offline", "restore"):
                self.assertTrue((root / ".host-e2e" / flag).is_file())
                self.assertFalse((other / ".host-e2e" / flag).exists())
            self.assertEqual(list((root / "Workspace").iterdir()), [])
            lab.verify()

    def test_preexisting_bytes_and_poisoned_environment(self):
        with self.isolated() as (lab, root, url):
            lab.request(url + "conflict")
            lab.verify()
            (root / "user/forbidden").touch()
            with self.assertRaisesRegex(RuntimeError, "side effect"):
                lab.verify()
            (root / "user/forbidden").unlink()
            (root / "Workspace").write_text("clobbered")
            with self.assertRaisesRegex(RuntimeError, "Modified input"):
                lab.verify()

    def test_borrowed_repositories_and_settings_files_are_immutable(self):
        for profile, mutated in (("projects", "Local Checkouts/store-api/added"),
                                 ("library", "user/.codex/sessions/Invoice.jsonl"),
                                 ("library", "user/.claude/settings.json"),
                                 ("library", "commands/executed"),
                                 ("library", "user/.cursor/mcp.json"),
                                 ("compatibility", "user/.codex/skills/monthly-sales/scripts/run.sh"),
                                 ("compatibility", "user/.codex/skills/monthly-sales/references/select.sql"),
                                 ("compatibility", "user/.codex/config.toml"),
                                 ("compatibility", "commands/executed"),
                                 ("startup", "commands/local-ledger"),
                                 ("settings", "imports/Original/notes.txt")):
            with self.isolated() as (lab, root, url):
                lab.request(url + profile)
                lab.verify()
                (root / mutated).write_text("unexpected")
                with self.assertRaises(RuntimeError):
                    lab.verify()

    def test_startup_lease_counts_handshakes_and_detects_shutdown(self):
        with self.isolated() as (lab, root, url):
            lab.request(url + "start")
            with self.assertRaises(ValueError):
                lab.request(url + "ledger")
        with self.isolated() as (lab, root, url):
            lab.request(url + "startup")
            self.assertEqual(lab.request(url + "ledger"), {"state": "new", "handshakes": 0})
            lease = root / ".host-e2e/live-ledger"
            with lease.open("wb") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX)
                handle.write(b"1")
                handle.flush()
                self.assertEqual(lab.request(url + "ledger"), {"state": "running", "handshakes": 1})
            self.assertEqual(lab.request(url + "ledger"), {"state": "stopped", "handshakes": 1})
            lab.verify()
            lease.write_bytes(b"111")
            with self.assertRaises(ValueError):
                lab.request(url + "ledger")
            lease.unlink()
            lease.symlink_to(lab.peer)
            with self.assertRaises(ValueError):
                lab.request(url + "ledger")

    def test_repair_is_limited_to_the_missing_library_working_directory(self):
        with self.isolated() as (lab, root, url):
            lab.request(url + "settings")
            with self.assertRaises(ValueError):
                lab.request(url + "restore-directory")
        with self.isolated() as (lab, root, url):
            lab.request(url + "library")
            folder = root / "commands"
            original = root / "original"
            folder.rename(original)
            folder.symlink_to(original)
            with self.assertRaises(ValueError):
                lab.request(url + "restore-directory")
            folder.unlink()
            original.rename(folder)
            self.assertFalse((folder / "working").exists())
            lab.request(url + "restore-directory")
            self.assertTrue((folder / "working").is_dir())
            with self.assertRaises(FileExistsError):
                lab.request(url + "restore-directory")
            lab.verify()

    def test_only_the_library_fixture_can_change_reviewed_input_once(self):
        with self.isolated() as (lab, root, url):
            lab.request(url + "settings")
            with self.assertRaises(ValueError):
                lab.request(url + "revise-skill")
        with self.isolated() as (lab, root, url):
            lab.request(url + "library")
            self.assertEqual((root / "user").stat().st_mode & 0o777, 0o700)
            folder = root / "user/.codex/skills/annual-report/references"
            original = folder.with_name("original")
            folder.rename(original)
            folder.symlink_to(original)
            with self.assertRaises(ValueError):
                lab.request(url + "revise-skill")
            folder.unlink()
            original.rename(folder)
            lab.request(url + "revise-skill")
            with self.assertRaises(FileExistsError):
                lab.request(url + "revise-skill")
            lab.verify()
            (folder / "revision.md").write_text("external change")
            with self.assertRaisesRegex(RuntimeError, "Modified input"):
                lab.verify()

    def test_peer_lease_fails_closed_without_signalling_a_pid(self):
        with self.isolated() as (lab, root, url):
            lab.request(url + "signed-out")
            controls = root / ".host-e2e"
            self.assertTrue((controls / "signed-out").exists())
            with (controls / "live-1").open("w") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX)
                with patch.object(fixtures.time, "monotonic", side_effect=[0, 6]):
                    with self.assertRaisesRegex(RuntimeError, "still running"):
                        lab.verify()
            lab.verify()


if __name__ == "__main__":
    unittest.main()
