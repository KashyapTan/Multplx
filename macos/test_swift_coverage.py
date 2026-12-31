"""Regression checks for the SwiftPM/XCUITest coverage union."""
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
import subprocess
from unittest.mock import patch

import swift_coverage as coverage
import swift_test_monitor as monitor


class CoverageTests(unittest.TestCase):
    def setUp(self):
        self.reports = {
            suite: {"suite": suite, "commit": coverage.os.environ.get("GITHUB_SHA"), "sources": "revision", "toolchain": "swift", "files": {
                "View.swift": {"hit": [1], "miss": [2]}, "Untested.swift": {"hit": [], "miss": [1]}
            }} for suite in coverage.SUITES
        }
        self.sizes = {"View.swift": 4, "Untested.swift": 1}

    def combine(self):
        return coverage.union(self.reports, "revision", self.sizes)

    def test_llvm_coordinates_include_zero_hit_files_and_optimized_out_lines(self):
        path = coverage.SOURCES / "View.swift"
        data = coverage.lines_from_lcov(f"SF:{path}\nDA:1,9\nDA:2,0\nDA:3,5\nLF:99\nend_of_record\n")
        self.reports["unit"]["files"].update(data)
        self.reports["chat"]["files"]["View.swift"] = {"hit": [2, 3], "miss": [4]}
        self.assertEqual(self.combine(), {"View.swift": (3, 4), "Untested.swift": (0, 1)})

    def test_rejects_missing_empty_malformed_or_mismatched_results(self):
        for field, value in [("suite", "chat"), ("sources", "other"), ("toolchain", "older")]:
            with self.subTest(field=field), patch.dict(self.reports["workspace-1"], {field: value}):
                with self.assertRaises(ValueError):
                    self.combine()
        files = self.reports["unit"]["files"]
        for hit, miss in [([], [1]), ([1], [1]), ([0], []), ([5], [])]:
            with self.subTest(hit=hit), patch.dict(files, {"View.swift": {"hit": hit, "miss": miss}}):
                with self.assertRaises(ValueError):
                    self.combine()
        del files["Untested.swift"]
        with self.assertRaises(ValueError):
            self.combine()
        with self.assertRaises(ValueError):
            coverage.lines_from_lcov(f"SF:{coverage.SOURCES}/View.swift\nDA:1,1\n")
        with self.assertRaises(ValueError):
            coverage.lines_from_lcov("SF:/tmp/Tests.swift\nDA:1,1\nend_of_record\n")

    def test_requires_each_shard_from_the_checked_out_commit_in_ci(self):
        with patch.dict(coverage.os.environ, GITHUB_SHA="abc"):
            for report in self.reports.values():
                report["commit"] = "abc"
            self.combine()
            for suite in coverage.SUITES:
                for stale in (None, "other"):
                    with patch.dict(self.reports[suite], commit=stale), self.assertRaises(ValueError):
                        self.combine()

    def test_an_early_exit_or_skipped_runtime_cannot_pass(self):
        def result(tests, problem=""):
            xml = "<testsuite>"
            for test in tests:
                suite, name = test.rsplit(".", 1)
                xml += f'<testcase classname="{suite}" name="{name}">{problem}</testcase>'
            return io.StringIO(xml + "</testsuite>")

        def discover(tests):
            return "\n".join(test if test.count(".") == 1
                              else "/".join(test.rsplit(".", 1)) for test in tests)

        tests = sorted(coverage.REQUIRED_TESTS) + ["MultplxTests.Suite.viewTest()"]
        discovery = discover(tests)
        with redirect_stdout(io.StringIO()):
            coverage.verify_swift_tests(discovery, result(tests))
        for invalid in (result(tests[:-1]), result(tests, "<skipped/>"), result(tests, "<failure/>"),
                        result(tests, "<error/>"), result(tests + [tests[-1]])):
            with self.assertRaises(ValueError):
                coverage.verify_swift_tests(discovery, invalid)
        for missing in coverage.REQUIRED_TESTS:
            incomplete = [test for test in tests if test != missing]
            with self.subTest(missing=missing), self.assertRaisesRegex(ValueError, "Missing private host"):
                coverage.verify_swift_tests(discover(incomplete), result(incomplete))

    def test_service_executable_is_measured_in_every_suite(self):
        for suite in coverage.SUITES:
            binary = Path("/products/MultplxPackageTests.xctest/Contents/MacOS/MultplxPackageTests"
                          if suite == "unit" else "/products/Multplx")
            source = "MultplxService/main.swift"
            lcov = f"SF:{coverage.SOURCES}/{source}\nDA:1,1\nend_of_record\n"
            with self.subTest(suite=suite), TemporaryDirectory() as tmp, patch.object(
                coverage, "inventory", return_value=("revision", {source: 1})
            ), patch.object(coverage.subprocess, "check_output", side_effect=[lcov, "Swift"]) as export:
                coverage.collect(suite, binary, "profile", Path(tmp) / "coverage.json")
                command = export.call_args_list[0].args[0]
                self.assertEqual(command[command.index("-object") + 1], Path("/products/MultplxService"))

    def test_unit_binaries_cover_combined_and_per_target_layouts(self):
        with TemporaryDirectory() as tmp, patch.object(coverage, "ROOT", Path(tmp)):
            products = Path(tmp) / "Products"

            def target(name):
                path = products / f"{name}.xctest" / "Contents/MacOS" / name
                path.parent.mkdir(parents=True)
                path.touch()
                return path

            for name in ("HostBridgeTests", "MultplxTests"):
                (Path(tmp) / "Tests" / name).mkdir(parents=True)
            host = target("HostBridgeTests")
            with self.assertRaises(ValueError):
                coverage.unit_binaries(products)
            app = target("MultplxTests")
            self.assertEqual(coverage.unit_binaries(products), [host, app])
            combined = target("MultplxPackageTests")
            self.assertEqual(coverage.unit_binaries(products), [combined])

    def test_ui_only_file_is_required_in_each_signed_shard_and_counted_in_union(self):
        with TemporaryDirectory() as tmp, patch.object(coverage, "SOURCES", Path(tmp)):
            name = "Multplx/NativeUITestHome.swift"
            source = Path(tmp) / name
            source.parent.mkdir()
            source.write_text("#if MULTPLX_UI_TESTS\nfunc check() {}\n#endif\n")
            self.sizes[name] = 3
            for suite in coverage.SUITES[1:]:
                with self.assertRaises(ValueError):
                    self.combine()
                self.reports[suite]["files"][name] = {"hit": [], "miss": [2]}
            self.assertEqual(self.combine()[name], (0, 1))
            source.write_text(source.read_text() + "func alsoInProduction() {}\n")
            with self.assertRaises(ValueError):
                self.combine()

    def test_companion_fixture_requires_every_signed_map_and_unions_all_lines(self):
        with TemporaryDirectory() as tmp, patch.object(coverage, "SOURCES", Path(tmp)):
            name = "Multplx/CompanionGitHubFixture.swift"
            source = Path(tmp) / name
            source.parent.mkdir()
            source.write_text("#if MULTPLX_UI_TESTS\nfunc a() {}\nfunc b() {}\nfunc c() {}\n#endif\n")
            _, sizes = coverage.inventory()
            self.assertEqual(sizes, {name: 5})
            self.sizes.update(sizes)
            for suite in coverage.SUITES[1:]:
                self.reports[suite]["files"][name] = {"hit": [], "miss": [2, 3, 4]}
            self.reports["chat"]["files"][name] = {"hit": [2], "miss": [3]}
            self.reports["workspace-2"]["files"][name] = {"hit": [3], "miss": [2]}
            self.assertEqual(self.combine()[name], (2, 3))
            for suite in coverage.SUITES[1:]:
                files = self.reports[suite]["files"]
                with self.subTest(suite=suite), patch.dict(files):
                    del files[name]
                    with self.assertRaisesRegex(ValueError, suite):
                        self.combine()
                    files[name] = {"hit": [], "miss": []}
                    with self.assertRaisesRegex(ValueError, "invalid or empty"):
                        self.combine()

    def test_unit_requires_mixed_sources_and_unknown_ui_guards(self):
        with TemporaryDirectory() as tmp, patch.object(coverage, "SOURCES", Path(tmp)):
            folder = Path(tmp) / "Multplx"
            folder.mkdir()
            for filename, text in [
                ("CompanionGitHubFixture.swift", "#if MULTPLX_UI_TESTS\na()\n#else\nb()\n#endif"),
                ("CompanionGitHubFixture.swift", "#if MULTPLX_UI_TESTS || DEBUG\na()\n#endif"),
                ("CompanionGitHubFixture.swift", "#if MULTPLX_UI_TESTS\na()\n#endif\nb()"),
                ("Other.swift", "#if MULTPLX_UI_TESTS\na()\n#endif"),
            ]:
                with self.subTest(filename=filename, text=text):
                    (folder / filename).write_text(text)
                    name = "Multplx/" + filename
                    sizes = {**self.sizes, name: len(text.splitlines())}
                    with self.assertRaisesRegex(ValueError, "unit: missing"):
                        coverage.validate(self.reports["unit"], "unit", "revision", sizes)

    def test_requires_all_suites_and_does_not_round_up_to_threshold(self):
        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()), patch.object(
            coverage, "inventory", return_value=("revision", {"View.swift": 30_000})
        ):
            root = Path(tmp)
            with self.assertRaises(FileNotFoundError):
                coverage.check(root)
            for hit in (17_000, 16_999):
                for name, report in self.reports.items():
                    report["files"] = {"View.swift": {
                        "hit": list(range(1, hit + 1)), "miss": list(range(hit + 1, 20_001))
                    }}
                    (root / f"multplx-swift-{name}.json").write_text(json.dumps(report))
                if hit == 17_000:
                    coverage.check(root)
                else:
                    with self.assertRaises(SystemExit):
                        coverage.check(root)


class SwiftProgressTests(unittest.TestCase):
    def test_failure_artifact_only_exports_bounded_source_methods_and_counts(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)

            def summary():
                monitor.failure_artifact(root)
                result = root / "swiftpm-failure.json"
                self.assertLess(result.stat().st_size, 2048)
                data = json.loads(result.read_text())
                result.unlink()
                return data

            self.assertEqual(summary()["xunit"], "unavailable")
            report = root / "swift.xml"
            report.write_text("<testsuite>private")
            self.assertEqual(summary()["xunit"], "malformed")
            report.write_text("""<testsuite>
              <testcase classname="HostBridgeTests.BridgeTests" name="testRealProcessReconnectAndScopedQuit(private)">
                <failure message="private">trace</failure></testcase>
              <testcase classname="MultplxTests.Suite" name="undeclaredSecret"><error/></testcase>
              <testcase classname="Other" name="testNotOurs"><failure/></testcase>
              <testcase classname="MultplxTests" name="::error::private"><failure/></testcase>
              <testcase classname="MultplxTests" name="private"><skipped/></testcase>
              <system-out>private</system-out></testsuite>""")
            self.assertEqual(summary(), {"xunit": "failed", "cases": 5, "failed": 4, "skipped": 1,
                                         "failed_methods": ["HostBridgeTests.testRealProcessReconnectAndScopedQuit"]})
            folder = root / "Tests" / "MultplxTests"
            folder.mkdir(parents=True)
            (folder / "Cases.swift").write_text("\n".join(f"func case{i}() {{}}" for i in range(20)))
            report.write_text("<testsuite>" + "".join(
                f'<testcase classname="MultplxTests" name="case{i}()"><failure/></testcase>'
                for i in range(20)) + "</testsuite>")
            with patch.object(monitor, "__file__", str(root / "monitor.py")):
                data = summary()
            self.assertEqual((data["failed"], len(data["failed_methods"])), (20, 10))
            long_name = "Long" * 56 + ".swift"
            (folder / long_name).write_text("func test() {}\n" * 8)
            (root / "swiftpm-locations.json").write_text(json.dumps(
                [[f"MultplxTests/{long_name}", line, 1] for line in range(1, 9)]))
            with patch.object(monitor, "__file__", str(root / "monitor.py")):
                bounded = summary()
            self.assertEqual(bounded["failed_methods"], data["failed_methods"])
            self.assertTrue(0 < len(bounded["issue_locations"]) < 8)

    def test_combined_and_split_streams_only_report_source_names(self):
        record = json.dumps({"kind": "event", "payload": {
            "kind": "testStarted",
            "testID": "MultplxTests.Scope/click(secret:)/Fixture.swift:1:2",
            "messages": [{"text": "private fixture"}],
        }})
        for name in ["events.jsonl", "swiftpm-test-output-abc/event-stream-0-MultplxTests.jsonl"]:
            with self.subTest(name=name), TemporaryDirectory() as tmp:
                directory = Path(tmp)
                stream = directory / name
                stream.parent.mkdir(exist_ok=True)
                offsets = {}
                stream.write_text(record[:20])
                self.assertEqual(list(monitor.updates(directory, offsets)), [])
                with stream.open("a") as handle:
                    handle.write(record[20:] + "\n")
                self.assertEqual(list(monitor.updates(directory, offsets)), ["MultplxTests.Scope/click"])
                self.assertEqual(list(monitor.updates(directory, offsets)), [])

    def test_ignore_arguments_and_reject_untrusted_identifiers(self):
        for kind, name, expected in [
            ("testCaseStarted", "MultplxTests.click", None),
            ("testStarted", "MultplxTests.bad\n::warning::", "Swift test"),
            ("testStarted", "HostBridgeTests.reconnect()/Test.swift:2:4", "HostBridgeTests.reconnect"),
        ]:
            record = {"kind": "event", "payload": {"kind": kind, "testID": name}}
            self.assertEqual(monitor.progress(json.dumps(record)), expected)

    def test_zero_exit_during_a_gui_test_fails_before_export(self):
        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()) as output:
            path = Path(tmp) / "results.xml"
            command = ["swift", "test", "--xunit-output", str(path)]
            name = "MultplxTests.Scope/navigation"
            self.assertEqual(monitor.result_status(command, 7, name, Path(tmp)), 7)
            self.assertEqual(monitor.result_status(command, 0, name, Path(tmp)), 1)
            for broken in ("<testsuites>\n", "<testsuites/>", "<testsuite><testcase/></testsuite>"):
                path.write_text(broken)
                self.assertEqual(monitor.result_status(command, 0, name, Path(tmp)), 1)
            self.assertIn(f"Last test event was {name}", output.getvalue())
            self.assertNotIn(str(path), output.getvalue())
            for problem in ("failure", "error", "skipped", None):
                issue = f"<{problem}/>" if problem else ""
                path.write_text(f'<testsuite><testcase classname="A" name="b">{issue}</testcase></testsuite>')
                self.assertEqual(monitor.result_status(command, 0, name, Path(tmp)), int(bool(problem)))

    def test_local_packaged_xunit_uses_bounded_monitor(self):
        with TemporaryDirectory() as tmp:
            for tool in ("swift", "python3"):
                stub = Path(tmp) / tool
                stub.write_text('#!/bin/sh\nprintf "%s\\n" "$0" "$@"\n')
                stub.chmod(0o755)
            # This check runs on Linux too. Exercise only the wrapper's routing.
            selector = Path(tmp) / "xcode-select"
            selector.write_text('#!/bin/sh\n[ "$1" = -p ] && echo /fixture/Developer\n')
            selector.chmod(0o755)
            (Path(tmp) / "dirname").symlink_to("/usr/bin/dirname")
            env = dict(PATH=tmp, MX_MAC_TEST_BUNDLE="/fixture.app")
            script = Path(__file__).with_name("test.sh")
            monitored = subprocess.check_output([script, "--xunit-output", "report.xml"], env=env, text=True)
            self.assertIn("swift_test_monitor.py", monitored)
            self.assertIn("--no-parallel", monitored)
            ordinary = subprocess.check_output([script, "--filter", "Example"], env=env, text=True)
            self.assertNotIn("swift_test_monitor.py", ordinary)

    def test_monitor_enables_loop_only_for_bounded_unit_run(self):
        command = ["swift", "test", "--disable-xctest", "--enable-swift-testing"]
        key = "MULTPLX_SWIFTPM_TEST_LOOP"
        with patch.dict(monitor.os.environ, {key: "1"}):
            self.assertNotIn(key, monitor.test_environment(command + ["list"], Path("/tmp")))
            for option in ("list", "--list-tests"):
                listing = command + ["--xunit-output", "x", option]
                self.assertNotIn(key, monitor.test_environment(listing, Path("/tmp")))
            self.assertNotIn(key, monitor.test_environment(["swift", "test", "--xunit-output", "x"], Path("/tmp")))
            self.assertEqual(monitor.test_environment(command + ["--xunit-output", "x"], Path("/tmp"))[key], "1")

    def test_failure_annotation_counts_only_fixed_events_and_validated_status(self):
        for filename in ("events.jsonl", "swiftpm-test-output-a/event-stream-x.jsonl"):
            with self.subTest(filename=filename), TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()) as output:
                directory = Path(tmp)
                stream = directory / filename
                stream.parent.mkdir(exist_ok=True)
                stream.write_text("".join(json.dumps({"kind": "event", "payload": {
                    "kind": kind, "testID": "private name", "message": "::warning::private"
                }}) + "\n" for kind in ("runStarted", "testStarted", "issueRecorded", "::error::private", [])) + "{")
                path = directory / "private.xml"
                path.write_text("<testsuites>private")
                self.assertEqual(monitor.result_status(["--xunit-output", str(path)], 8, "private", directory), 8)
                self.assertEqual(output.getvalue(), "::error::SwiftPM status=8 xunit=malformed cases=0 "
                                 "runStarted=1 runEnded=0 testStarted=1 testEnded=0 issueRecorded=1\n")

    def test_failure_locations_are_deduplicated_bounded_and_never_override_result(self):
        for filename in ("events.jsonl", "swiftpm-test-output-a/event-stream-x.jsonl"):
            with self.subTest(filename=filename), TemporaryDirectory() as tmp:
                root = Path(tmp)
                stream = root / filename
                stream.parent.mkdir(exist_ok=True)
                source = root / "Tests/MultplxTests/Reader.swift"
                source.parent.mkdir(parents=True)
                source.write_text("func check() {}\n" * 12)
                xml = root / "swift.xml"
                command = ["--xunit-output", str(xml)]
                xml.write_text('<testsuite><testcase classname="A" name="b"><failure/></testcase></testsuite>')
                stream.write_text("".join(json.dumps({"kind": "event", "payload": {
                    "kind": "issueRecorded", "testID": "private", "messages": ["::warning::private"],
                    "issue": {"isKnown": False, "sourceLocation": {
                        "fileID": "MultplxTests/Reader.swift", "filePath": "/private", "line": line, "column": 6}}
                }}) + "\n" for line in [1, *range(1, 13)]) + "{")
                with patch.object(monitor, "__file__", str(root / "monitor.py")), redirect_stdout(io.StringIO()) as output:
                    with patch.dict(monitor.os.environ, GITHUB_ACTIONS="true", RUNNER_TEMP=str(root)):
                        self.assertEqual(monitor.result_status(command, 9, "private", root), 9)
                    monitor.failure_artifact(root)
                    artifact = (root / "swiftpm-failure.json").read_text()
                    self.assertNotIn("private", artifact)
                    self.assertNotIn("private", (root / "swiftpm-locations.json").read_text())
                    self.assertEqual(json.loads(artifact), {
                        "xunit": "failed", "cases": 1, "failed": 1, "skipped": 0, "failed_methods": [],
                        "issue_locations": [{"file": "macos/Tests/MultplxTests/Reader.swift",
                                             "line": n, "column": 6} for n in range(1, 9)]})
                self.assertEqual(output.getvalue().splitlines(), [
                    "::error::SwiftPM status=9 xunit=failed cases=1 runStarted=0 runEnded=0 "
                    "testStarted=0 testEnded=0 issueRecorded=13",
                    *(f"::error file=macos/Tests/MultplxTests/Reader.swift,line={n},col=6::SwiftPM test issue"
                      for n in range(1, 9))])
                with redirect_stdout(io.StringIO()) as output, patch.object(
                        monitor, "issue_annotation", side_effect=OSError()):
                    self.assertEqual(monitor.result_status(command, 0, "Swift test", root), 1)
                    self.assertIn("issueRecorded=13", output.getvalue())
                xml.write_text('<testsuite><testcase classname="A" name="b"/></testsuite>')
                with redirect_stdout(io.StringIO()) as output:
                    self.assertEqual(monitor.result_status(command, 0, "private", root), 0)
                    self.assertEqual(output.getvalue(), "")

    def test_failure_artifact_rechecks_runner_coordinates_and_ignores_invalid_handoffs(self):
        with TemporaryDirectory() as tmp, patch.object(monitor, "__file__", str(Path(tmp) / "monitor.py")):
            root = Path(tmp)
            source = root / "Tests/HostBridgeTests/Bridge.swift"
            source.parent.mkdir(parents=True)
            source.write_text("func test() {}\n")
            source.with_name("Alias.swift").symlink_to(source)
            handoff = root / "swiftpm-locations.json"
            artifact = root / "swiftpm-failure.json"

            def summary():
                monitor.failure_artifact(root)
                data = json.loads(artifact.read_text())
                artifact.unlink()
                return data

            baseline = summary()
            file_id = "HostBridgeTests/Bridge.swift"
            row = [file_id, 1, 3]
            for data in (b"{", b"\xff", b"[" * 2000, b" " * 4096 + json.dumps([row]).encode(),
                         json.dumps([row] * 9).encode(), b'{"messages":"private"}'):
                handoff.write_bytes(data)
                self.assertEqual(summary(), baseline)
            handoff.write_text(json.dumps([row, row, ["HostBridgeTests/Alias.swift", 1, 1],
                                           ["../private", 1, 1], [file_id, 1, True], [file_id, 2, 1],
                                           [file_id, 1, 3, "private"], {"file": "private"}]))
            self.assertEqual(summary(), dict(baseline, issue_locations=[
                {"file": "macos/Tests/HostBridgeTests/Bridge.swift", "line": 1, "column": 3}]))
            saved = root / "other"
            handoff.rename(saved)
            handoff.symlink_to(saved)
            self.assertEqual(summary(), baseline)

    def test_failure_artifact_rejects_non_failures_and_keeps_existing_handoff(self):
        with TemporaryDirectory() as tmp, patch.object(monitor, "__file__", str(Path(tmp) / "monitor.py")):
            root = Path(tmp)
            source = root / "Tests/PowerLeaseTests/Lease.swift"
            source.parent.mkdir(parents=True)
            source.write_text("func test() {}\n")
            handoff = root / "swiftpm-locations.json"
            command = ["--xunit-output", str(root / "swift.xml")]
            issue = dict(isKnown=False, sourceLocation=dict(fileID="PowerLeaseTests/Lease.swift", line=1, column=3))
            stream = root / "events.jsonl"
            with redirect_stdout(io.StringIO()), patch.dict(
                    monitor.os.environ, GITHUB_ACTIONS="true", RUNNER_TEMP=str(root)):
                for item in (dict(issue, isKnown=True), dict(issue, severity="warning"), dict(issue, isFailure=False),
                             issue):
                    stream.write_text(json.dumps({"kind": "event", "payload": {"kind": "issueRecorded",
                                                  "issue": item, "message": "private"}}))
                    self.assertEqual(monitor.result_status(command, 17, "private", root), 17)
                    if item != issue:
                        self.assertFalse(handoff.exists())
                self.assertEqual(json.loads(handoff.read_text()), [["PowerLeaseTests/Lease.swift", 1, 3]])
                handoff.write_text("private")
                self.assertEqual(monitor.result_status(command, 17, "private", root), 17)
                self.assertEqual(handoff.read_text(), "private")

    def test_only_actions_swift_report_can_leave_coordinates(self):
        with TemporaryDirectory() as tmp, patch.object(monitor, "__file__", str(Path(tmp) / "monitor.py")):
            root = Path(tmp)
            source = root / "Tests/MultplxTests/Example.swift"
            source.parent.mkdir(parents=True)
            source.write_text("func test() {}\n")
            issue = dict(isKnown=False, sourceLocation=dict(fileID="MultplxTests/Example.swift", line=1, column=1))
            (root / "events.jsonl").write_text(json.dumps({
                "kind": "event", "payload": {"kind": "issueRecorded", "issue": issue}}))
            report = root / "swift.xml"
            relative = Path(monitor.os.path.relpath(root))
            for actions, runner, path in (("true", None, report), ("false", root, report),
                                          ("true", root / "other", report), ("true", root, root / "local.xml"),
                                          ("true", relative, relative / "swift.xml")):
                env = {"GITHUB_ACTIONS": actions}
                if runner is not None:
                    env["RUNNER_TEMP"] = str(runner)
                with self.subTest(env=env, path=path), redirect_stdout(io.StringIO()), \
                        patch.dict(monitor.os.environ, env, clear=True):
                    command = ["--xunit-output", str(path)]
                    self.assertEqual(monitor.result_status(command, 4, "private", root), 4)
                    self.assertFalse((root / "swiftpm-locations.json").exists())

    def test_issue_location_requires_real_test_source_and_valid_coordinates(self):
        with TemporaryDirectory() as tmp, patch.object(monitor, "__file__", str(Path(tmp) / "monitor.py")):
            root = Path(tmp) / "Tests/HostBridgeTests"
            root.mkdir(parents=True)
            source = root / "Bridge.swift"
            source.write_text("func test() {}\n")
            (root / "Alias.swift").symlink_to(source)
            location = dict(fileID="HostBridgeTests/Bridge.swift", line=1, column=4)
            issue = dict(isKnown=False, isFailure=True, severity="error", sourceLocation=location)
            self.assertEqual(monitor.issue_annotation(issue),
                             "::error file=macos/Tests/HostBridgeTests/Bridge.swift,line=1,col=4::SwiftPM test issue")
            for invalid in (None, [], {}, dict(issue, isKnown=True), dict(issue, isFailure=False),
                            dict(issue, severity="warning"), dict(issue, sourceLocation=[])):
                self.assertIsNone(monitor.issue_annotation(invalid))
            for override in (dict(line=False), dict(line=0), dict(line=2), dict(column=99), dict(column="4"),
                             dict(fileID="HostBridgeTests/Alias.swift"), dict(fileID="HostBridgeTests/Other.swift"),
                             dict(fileID="../HostBridgeTests/Bridge.swift"), dict(fileID=str(source)),
                             dict(fileID="HostBridgeTests/Bridge.swift\n::error::private")):
                self.assertIsNone(monitor.issue_annotation(dict(issue, sourceLocation={**location, **override})))

    def test_only_direct_swiftpm_helpers_qualify_for_diagnostics(self):
        responses = [b"1 2 3", "42 /tools/swiftpm-testing-helper", "42 /tools/swiftc",
                     "77 /tools/swiftpm-testing-helper"]
        with patch.object(monitor.subprocess, "run", side_effect=[
            subprocess.CompletedProcess([], 0, stdout=response) for response in responses
        ]):
            self.assertEqual(list(monitor.helpers(42)), [1])
