"""Regression checks for the SwiftPM/XCUITest coverage union."""
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import swift_coverage as coverage


class CoverageTests(unittest.TestCase):
    def setUp(self):
        self.reports = {
            suite: {"suite": suite, "sources": "revision", "toolchain": "swift", "files": {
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
            with self.subTest(field=field), patch.dict(self.reports["workspace"], {field: value}):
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

    def test_an_early_exit_or_skipped_runtime_cannot_pass(self):
        runtime = "packagedRuntimeFeedsPortfolioAndRecoversVizConnection()"
        discovery = f"MultplxTests.{runtime}\nMultplxTests.Suite/viewTest()"
        result = f'<testsuite><testcase classname="MultplxTests" name="{runtime}">{{}}</testcase>'
        partial = result.format("") + "</testsuite>"
        complete = result + '<testcase classname="MultplxTests.Suite" name="viewTest()"/></testsuite>'
        with redirect_stdout(io.StringIO()):
            coverage.verify_swift_tests(discovery, io.StringIO(complete.format("")))
        skipped = partial.replace("</testsuite>", '<testcase classname="MultplxTests" name="installedCodexHistory()">'
                                                  '<skipped/></testcase></testsuite>')
        with redirect_stdout(io.StringIO()):
            coverage.verify_swift_tests(discovery.replace("Suite/viewTest", "installedCodexHistory"), io.StringIO(skipped))
        unplanned = complete.format("").replace('name="viewTest()"/>', 'name="viewTest()"><skipped/></testcase>')
        for invalid in (partial, unplanned, complete.format("<skipped/>"), complete.format("<failure/>")):
            with self.assertRaises(ValueError):
                coverage.verify_swift_tests(discovery, io.StringIO(invalid))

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
