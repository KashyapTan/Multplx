"""Exercise the real plan and failure handling without installing or building."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

api = runpy.run_path(str(Path(__file__).with_name("preflight")))
jobs = api["workflow"]()


def plan(mode="full", names=None, system="Darwin", **flags):
    options = dict(mode=mode, jobs=1, scratch_install=False, disposable_mac=False)
    return api["stages"](SimpleNamespace(**{**options, **flags}), names, system, jobs)


class PlanTests(unittest.TestCase):
    def test_full_uses_actual_pr_contracts(self):
        full = plan()
        for lane in api["LANES"]:
            command = f"target/release/mx test-run --lane {lane}"
            self.assertIn(command, full[lane]["command"])
            self.assertIn(command, str(jobs["tests-" + lane]))
        self.assertEqual(tuple(full["aggregate"]["needs"]), api["LANES"])
        self.assertIn("cargo test --locked --workspace", full["rust-tests"]["command"])
        self.assertIn("MX_HOST_E2E ok", full["host-e2e"]["command"])
        self.assertIn("bash ci/rust-coverage", full["rust-coverage"]["command"])
        self.assertIn("cargo audit --deny warnings", full["rust-advisories"]["command"])
        for check in ["mac-app", "mac-distribution", "swift-tests", "swift-coverage",
                      "platform-package", "homebrew-pr", "mac-pi", "rust-coverage", "other-platform"]:
            self.assertTrue(full[check]["skip"], check)
        self.assertFalse(plan(system="Linux")["rust-coverage"]["skip"])
        for name, stage in full.items():
            if not stage["skip"]:
                self.assertNotRegex(stage["command"], r"macos/(build|test-bundle|test-ui)\.sh|--install|publish\.sh")
            self.assertEqual(0, subprocess.call(["/bin/bash", "-n", "-c", stage["command"]]), name)

    def test_complete_local_mac_plan(self):
        from verification import STAGES
        full = plan(disposable_mac=True, native_only=True, scratch_install=True)
        selected = set().union(*(api["select"](full, key) for key in STAGES))
        self.assertTrue({"rust-tests", "host-e2e", "platform-package", "swift-tests",
                         "mac-distribution", "ui-chat", "ui-workspace-1", "ui-workspace-2",
                         "swift-coverage", "mac-relink", "release"} <= selected)
        self.assertTrue(selected.isdisjoint({"homebrew-pr", "mac-pi", "rust-coverage", "other-platform"}))
        for name in selected:
            self.assertFalse(full[name]["skip"], name)
            self.assertTrue(full[name]["command"], name)
            self.assertEqual(0, subprocess.call(["/bin/bash", "-n", "-c", full[name]["command"]]), name)

    def test_parallel_lanes_preserve_every_stage(self):
        from verification import MAC_LANES, STAGES
        self.assertCountEqual([stage for lane in MAC_LANES.values() for stage in lane], STAGES)
        for lane, required in MAC_LANES.items():
            full = plan(disposable_mac=True, scratch_install=True, native_only=True, native_lane=lane)
            selected = set().union(*(api["select"](full, key) for key in required))
            self.assertEqual(selected & set(STAGES), set(required))
            for key in selected:
                self.assertTrue(full[key]["command"])
                self.assertFalse(full[key]["skip"])
            if lane == "host":
                self.assertIn("mac-distribution", full["host-e2e"]["needs"])
                self.assertEqual(full["host-e2e"]["env"]["CARGO_TARGET_DIR"], str(api["ROOT"] / "target"))
            if lane == "app":
                self.assertIn("swift-coverage", selected)
                self.assertEqual(len([x for x in selected if x.startswith("ui-") and x != "ui-guards"]), 3)

    def test_audit_requires_a_successful_exact_pin_before_scanning(self):
        command = plan()["rust-advisories"]["command"]
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "python3").symlink_to(sys.executable)
            cargo = root / "cargo"
            cargo.write_text("""#!/bin/bash
echo "$*" >> calls
case "$*" in
    'audit --version') printf '%s' "$VERSION"; exit "$PROBE" ;;
    'audit --deny warnings') exit "$SCAN" ;;
    *) exit 99 ;;
esac
""")
            cargo.chmod(0o755)
            pin = "cargo-audit 0.22.2\n"
            for banner, probe, scan, expected in [
                (pin, 0, 0, 0),
                ("cargo-audit-audit 0.22.2\n", 0, 0, 0),
                ("cargo-audit 0.22.1\n", 0, 0, 1),
                ("cargo-audit-audit 0.22.20\n", 0, 0, 1),
                ("cargo-audit 0x22x2\n", 0, 0, 1),
                ("cargo-audit 0.22.2-dev\n", 0, 0, 1),
                ("unexpected " + pin, 0, 0, 1),
                (pin + "cargo-audit 0.23.0\n", 0, 0, 1),
                ("", 0, 0, 1),
                (pin, 17, 0, 17),
                (pin, 0, 23, 23),
            ]:
                with self.subTest(banner=banner, probe=probe, scan=scan):
                    calls = root / "calls"
                    calls.write_text("")
                    env = dict(PATH=str(root), VERSION=banner, PROBE=str(probe), SCAN=str(scan))
                    result = subprocess.run(["/bin/bash", "-euo", "pipefail", "-c", command],
                                            env=env, cwd=root, capture_output=True)
                    self.assertEqual(result.returncode, expected)
                    wanted = ["audit --version"]
                    if expected in (0, 23):
                        wanted.append("audit --deny warnings")
                    self.assertEqual(calls.read_text().splitlines(), wanted)

    def test_swift_build_uses_selected_testing_framework_without_running_tests(self):
        command = plan("fast", {"macos/Package.swift"})["swift-build"]["command"]
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            developer = root / "Command Line Tools"
            frameworks = developer / "Library/Developer/Frameworks"
            for tool, body in [("xcode-select", 'echo "$DEVELOPER_DIR"'), ("swift", 'printf "%s\\n" "$@"')]:
                (root / tool).write_text("#!/bin/bash\n" + body + "\n")
                (root / tool).chmod(0o755)
            env = dict(DEVELOPER_DIR=str(developer), PATH=f"{root}:/usr/bin:/bin")

            def arguments(cmd):
                return subprocess.check_output(["/bin/bash", "-c", cmd], cwd=api["ROOT"], env=env, text=True).splitlines()

            xcode = arguments(command)
            self.assertEqual(xcode[0], "build")
            self.assertIn("--build-tests", xcode)
            self.assertIn("--force-resolved-versions", xcode)
            self.assertEqual(xcode[xcode.index("--jobs") + 1], "1")
            self.assertNotIn("-F", xcode)
            (frameworks / "Testing.framework").mkdir(parents=True)
            build = arguments(command)
            self.assertEqual(build[0], "build")
            self.assertIn("--build-tests", build)
            self.assertNotIn("--no-parallel", build)
            self.assertIn("--disable-xctest", build)
            self.assertIn("--enable-swift-testing", build)
            self.assertEqual(build.count(str(frameworks)), 3)
            self.assertIn(str(frameworks / "../usr/lib"), build)
            execute = arguments("./macos/test.sh --skip-build list")
            self.assertEqual(execute[0], "test")
            self.assertIn("--no-parallel", execute)
            self.assertEqual(execute.count(str(frameworks)), 3)
            self.assertEqual(execute[-2:], ["--skip-build", "list"])

    def test_host_log_and_marker_are_independent(self):
        marker = "MX_HOST_E2E ok"
        for stdout, stderr, host_exit, expected in [
            (marker, "diagnostic", 0, 0),
            (marker, "host failed after marker", 23, 23),
            ("no marker", marker, 0, 1),
            (marker + " extra", "diagnostic", 0, 1),
        ]:
            with self.subTest(stdout=stdout, stderr=stderr), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                stub = root / "crates/multplx-host/tests/host_e2e.sh"
                stub.parent.mkdir(parents=True)
                stub.write_text(f'echo first\necho "{stderr}" >&2\necho "{stdout}"\nexit {host_exit}\n')
                stage = plan()["host-e2e"]
                stage["needs"] = ()  # Run the actual shell pipeline without the toolchain probes.
                manifest = dict(scope="host-e2e", source={})
                env = api["environment"](root, "fixture", 1)
                with patch.dict(api["execute"].__globals__, ROOT=root, source=lambda: {}), redirect_stdout(io.StringIO()):
                    code = api["execute"]({"host-e2e": stage}, manifest, env, ["./ci/preflight", "full"])
                report = json.loads((root / "report.json").read_text())
                result = report["stages"]["host-e2e"]
                self.assertEqual(code, int(expected != 0))
                self.assertEqual(report["exit"], code)
                self.assertEqual(result["code"], expected)
                self.assertEqual(result["status"], "failed" if expected else "passed")
                self.assertCountEqual(Path(result["log"]).read_text().splitlines(), ["first", stdout, stderr])

    def test_host_profile_must_be_new_and_match_the_instrumented_child(self):
        require = runpy.run_path(str(Path(__file__).with_name("coverage_probe.py")))["require_host"]
        build = "a" * 40
        with tempfile.TemporaryDirectory() as folder, patch.object(subprocess, "check_output") as readelf:
            target = Path(folder)
            readelf.return_value = "No build ID"
            with self.assertRaisesRegex(RuntimeError, "SHA-1 build ID"):
                require(target, [])
            readelf.return_value = f"    Build ID: {build}\n"
            (target / f"Multplx-{'b' * 40}-1_0.profraw").write_bytes(b"harness")
            with self.assertRaisesRegex(RuntimeError, "fresh host profile"):
                require(target, [])
            profile = target / f"Multplx-{build}-2_0.profraw"
            profile.touch()
            with self.assertRaisesRegex(RuntimeError, "fresh host profile"):
                require(target, [])
            profile.write_bytes(b"host")
            with self.assertRaisesRegex(RuntimeError, "fresh host profile"):
                require(target, [profile])
            with redirect_stdout(io.StringIO()):
                require(target, [])
            self.assertEqual(readelf.call_args.args[0], ["readelf", "-n", target / "debug/multplx-host"])

    def test_mac_replay_keeps_all_required_shards(self):
        replay = api["select"](plan(disposable_mac=True), "swift-coverage")
        actual = [name[3:] for name in replay if name.startswith("ui-")]
        expected = [suite for group in jobs["swift-coverage"]["needs"]
                    for suite in jobs[group]["strategy"]["matrix"]["ui"]]
        self.assertEqual(actual, expected)
        self.assertCountEqual(actual, ["workspace-1", "workspace-2", "chat"])
        self.assertEqual(set(replay) - {"ui-" + name for name in actual}, {"mac-app", "swift-tests", "swift-coverage"})
        self.assertFalse(any(stage["skip"] for stage in replay.values()))
        self.assertFalse(plan(scratch_install=True)["platform-package"]["skip"])
        with self.assertRaises(ValueError):
            api["select"](plan(), "typo")

    def test_bottle_gate_rejects_incomplete_combined_jobs(self):
        root = Path(__file__).resolve().parents[1]
        workflow = Path(".github/workflows/ci.yml")
        original = (root / workflow).read_text()
        with tempfile.TemporaryDirectory() as folder:
            scratch = Path(folder)
            (scratch / workflow).parent.mkdir(parents=True)
            for path in ("ci/rust-coverage", "crates/multplx-host/tests/host_e2e.sh"):
                (scratch / path).parent.mkdir(parents=True)
                (scratch / path).symlink_to(root / path)

            def check(contents):
                (scratch / workflow).write_text(contents)
                return subprocess.run(["ruby", root / "packaging/homebrew/test-gate.rb"],
                                      cwd=scratch, text=True, capture_output=True)

            self.assertEqual(check(original).returncode, 0)
            for before, after, message in [
                ("ui: [workspace-2]", "ui: [chat]", "Incomplete native UI gate"),
                ("needs: [mac-app, mac-app-tail]", "needs: mac-app", "Missing Swift coverage gate"),
                ("./macos/test-bundle.sh --swift-tests", "true", "Missing packaged Swift tests"),
                ("./macos/test-bundle.sh\n", "true\n", "Missing standalone Mac checks"),
                ('clone="$RUNNER_TEMP/Multplx"', 'clone="$GITHUB_WORKSPACE"', "Missing standalone Mac checks"),
                ("steps.standalone.outcome", "true", "Missing private host proof"),
                ("steps.relink.outcome", "true", "Missing Mac Pi compatibility checks"),
                ("steps.pi_tools.outcome", "success()", "Missing Mac Pi compatibility checks"),
                ("$CLI_VERIFIED != success", "false", "Missing Mac Pi compatibility checks"),
                ("grep -Fx 'MX_HOST_E2E ok'", "true", "Missing private host proof"),
                ("cargo clean --release", "true", "Missing Rust release checks"),
                ("cmp target/release/mx -", "true", "Missing Rust release checks"),
                ("./macos/lint.sh", "true", "Missing native Swift checks"),
                ("python3 -B macos/test_ui_harness.py", "true", "Missing native Swift checks"),
                ("git diff --quiet HEAD", "true", "Missing private host proof"),
                ("$version == 1.9.0", "$version != 1.9.0", "Missing Mac Pi compatibility checks"),
                ('pids+=("$!")', 'true', "Missing Mac Pi compatibility checks"),
                ("0.81.1 1.9.0", "1.9.0", "Missing Mac Pi compatibility checks"),
                ("MX_MAC_PI_MCP_FIXTURE=1", "", "Missing Mac Pi compatibility checks"),
                ('wait "$pid" || status=1', 'wait "$pid" || true', "Missing Mac Pi compatibility checks"),
            ]:
                with self.subTest(change=before):
                    result = check(original.replace(before, after))
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(message, result.stderr)

    def test_fast_routes_and_conservative_fallback(self):
        rust = plan("fast", {"crates/multplx-host/src/lib.rs"})
        self.assertIn("-p multplx-host", rust["rust-tests"]["command"])
        self.assertNotIn("release", rust)
        self.assertNotIn("swift-build", rust)
        self.assertNotIn("naming", rust)
        self.assertNotIn("naming", plan())
        for source in ("ci/preflight", ".github/workflows/ci.yml"):
            check = plan("fast", {source})["naming"]
            self.assertEqual(check["command"], "bash tests/mx-naming.test.sh")
            self.assertEqual(check["needs"], ("invariants",))
        self.assertIn("swift-build", plan("fast", {"macos/Package.swift"}))
        shell = plan("fast", {"tests/mx-test-run.test.sh"})
        self.assertIn("tests/mx-test-run.test.sh", shell["subjects"]["command"])
        self.assertIn("release", api["select"](shell, "subjects"))
        self.assertIn("--workspace", plan("fast")["rust-tests"]["command"])
        self.assertIn("swift-build", plan("fast"))

    def test_changed_inventory_includes_deletions_and_timing_inputs(self):
        for name in ("tests/removed.test.sh", "crates/multplx-cli/src/tooling/test_manifest.tsv",
                     "crates/multplx-cli/src/tooling/runner.rs", "docs/mx-test-performance-baseline.json"):
            fast = plan("fast", {name})
            self.assertEqual(fast["test-coverage"]["needs"], ("release",))
            self.assertNotIn("subjects", fast)
        syntax = plan("fast", {"tests/cmux-test-safety.sh"})["syntax"]["command"]
        self.assertIn("tests/*.sh", syntax)
        self.assertIn('Path("ci").glob("*.py")', syntax)

    def test_local_snapshot_and_divergent_changes(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict(api["source"].__globals__, ROOT=Path(folder)):
            root = Path(folder)

            def git(*args):
                subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                                "-c", "core.hooksPath=/dev/null", *args], cwd=root, check=True,
                               env={"PATH": os.environ["PATH"], "HOME": folder, "GIT_CONFIG_NOSYSTEM": "1"})

            git("init", "-q", "-b", "feature")
            inventory = root / "docs/documentation-audiences.json"
            inventory.parent.mkdir()
            inventory.write_text(json.dumps({"scope": {"excludedPrefixes": ["fixture-private/"]}}))
            git("add", ".")
            git("commit", "-qm", "base")
            excluded = root / "fixture-private" / "note"
            excluded.parent.mkdir()
            excluded.write_text("must stay unread")
            with patch.object(Path, "read_bytes", side_effect=AssertionError):
                with self.assertRaisesRegex(ValueError, "Refusing to read private paths"):
                    api["source"]()
            inventory.write_text(json.dumps({"scope": {"excludedPrefixes": []}}))
            with self.assertRaisesRegex(ValueError, "Refusing to read private paths"):
                api["source"]()
            excluded.unlink()
            git("restore", "docs/documentation-audiences.json")
            self.assertIsNone(api["changes"]("missing", api["source"]())[0])
            self.assertIsNone(api["changes"]("HEAD", api["source"]())[0])
            git("checkout", "-qb", "incoming")
            (root / "other").write_text("other")
            git("add", ".")
            git("commit", "-qm", "other")
            git("checkout", "-q", "feature")
            (root / "mine").write_text("mine")
            git("add", ".")
            git("commit", "-qm", "mine")
            (root / "staged").write_text("index")
            git("add", ".")
            (root / "mine").write_text("unstaged")
            (root / "untracked path").write_text("new")
            before = api["source"]()
            self.assertEqual(before["dirty"], ["mine", "staged", "untracked path"])
            self.assertEqual(api["changes"]("incoming", before)[0], {*before["dirty"], "other"})
            (root / "untracked path").write_text("modified")
            self.assertNotEqual(before, api["source"]())

    def test_failure_blocking_omissions_and_ambient_credentials(self):
        with tempfile.TemporaryDirectory() as folder, redirect_stdout(io.StringIO()), patch.dict(
            os.environ, MULTPLX_SIGN_IDENTITY="secret", MX_CODEX_LIVE_E2E="1", GITHUB_TOKEN="secret"
        ):
            run = Path(folder)
            revision = api["source"]()
            env = api["environment"](run, revision["head"], 1)
            self.assertFalse({"MULTPLX_SIGN_IDENTITY", "MX_CODEX_LIVE_E2E", "GITHUB_TOKEN"} & set(env))
            self.assertEqual(env["HOME"], str(run / "home"))
            manifest = dict(scope="fake", source=revision)
            tasks = api["select"](plan(), "homebrew-pr")
            self.assertEqual(api["execute"](tasks, manifest, env, []), 2)
            self.assertEqual(tasks["homebrew-pr"]["status"], "ci-only")
            tasks = api["select"](plan(), "release")
            tasks["tools"]["command"] = "false | cat"
            tasks["release"]["command"] = "exit 66"
            self.assertEqual(api["execute"](tasks, manifest, env, ["./ci/preflight", "full"]), 1)
            report = json.loads((run / "report.json").read_text())
            self.assertEqual(report["stages"]["release"]["status"], "blocked")
            self.assertEqual(report["stages"]["tools"]["replay"], "./ci/preflight full --stage tools")
            subject = dict(command="true", needs=[], skip="", env={})
            self.assertEqual(api["execute"]({"subjects": subject}, manifest, env, []), 1)
            (run / "subjects.json").write_text(json.dumps({"scripts": [{"path": "test", "gate_skip": True}]}))
            subject["skip"] = ""
            self.assertEqual(api["execute"]({"subjects": subject}, manifest, env, []), 2)
            self.assertEqual(subject["status"], "omitted")
            manifest["source"] = {}
            self.assertEqual(api["execute"]({}, manifest, env, []), 1)
            self.assertFalse(manifest["source_unchanged"])


if __name__ == "__main__":
    unittest.main()
