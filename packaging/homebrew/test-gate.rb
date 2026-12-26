# Verify the dependency graph in CI and recheck actual outcomes before a main build.
require "json"
require "yaml"

workflow = YAML.safe_load(File.read(".github/workflows/ci.yml"), aliases: true)
jobs = workflow.fetch("jobs")
abort "CI must default to read-only" unless workflow["permissions"] == { "contents" => "read" }
# Psych in YAML 1.1 mode parses the plain "on" key as true.
triggers = workflow.fetch("on") { workflow.fetch(true) }
abort "Unexpected CI trigger" unless triggers == { "push" => { "branches" => ["main"] }, "pull_request" => nil }
publication = %w[homebrew publish-platform release-homebrew publish-homebrew]
tests = jobs.keys - publication - ["homebrew-pr"]
main = jobs.fetch("homebrew")
abort "Every CI job must gate the bottle upload" unless main.fetch("needs").sort == tests.sort
# If a job is removed from both jobs and needs, a dynamic comparison alone
# would allow the smaller graph to pass.
required = %w[
  mac-app mac-distribution swift-coverage host-e2e mac-pi
  rust rust-release rust-advisories rust-coverage test-coverage invariants
  tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-serial tests-timing-aggregate
]
abort "Missing checks: #{required - tests}" unless (required - tests).empty?
abort "Compatibility package must run on PRs" unless jobs.fetch("homebrew-pr")["if"] == "github.event_name == 'pull_request'"
jobs.each do |name, job|
  abort "Failure ignored in #{name}" if job["continue-on-error"] || job.fetch("steps").any? { |step| step["continue-on-error"] }
  if name == "release-homebrew"
    abort "Unexpected release permissions" unless job["permissions"] == { "contents" => "write" }
  else
    abort "Unexpected permissions on #{name}" if job["permissions"]
  end
  unless %w[release-homebrew publish-homebrew].include?(name)
    abort "Unexpected credentials in #{name}" if job["environment"] || job.to_json.match?(/secrets(?:\.|\[)|github\.token/i)
  end
  job.fetch("steps").each do |step|
    next unless step["uses"].to_s.start_with?("actions/checkout@")
    abort "Persisted credentials in #{name}" unless step.dig("with", "persist-credentials") == false
  end
end

%w[rust rust-release host-e2e publish-platform].each do |name|
  abort "Missing platform in #{name}" unless jobs[name].dig("strategy", "matrix") == { "os" => %w[ubuntu-latest macos-latest] }
end
debug = jobs.fetch("rust").fetch("steps")
release = jobs.fetch("rust-release").fetch("steps")
abort "Rust test and package setup diverged" unless debug.take(5) == release.take(5)
abort "Missing required Rust checks" unless debug.drop(5).map { |step| step["run"] } == [
  "cargo fmt --all -- --check",
  "cargo clippy --locked --workspace --all-targets --all-features -- -D warnings",
  "cargo test --locked --workspace"
] && debug.drop(5).none? { |step| step["if"] }
selection = "cargo build --release --workspace --locked --bin mx"
abort "Missing Rust release checks" unless release.drop(5).size == 5 &&
  release.drop(5).none? { |step| step["if"] } &&
  release[5]["run"] == "cargo build --release --workspace --locked" &&
  release[6]["run"] == "packaging/verify-platform.sh" &&
  release[7]["run"].include?("cmp .pi/extensions/mx-native-chat.ts -") &&
  release[8]["run"] == "target/release/mx test-run --family pure-contract-unit --jobs auto" &&
  release[9]["run"].lines.map(&:strip).reject { |line| line.start_with?("#") } == [
    "set -euo pipefail",
    "cargo clean --release --locked -p multplx-cli", "test ! -e target/release/mx",
    selection, 'name="multplx-${{ runner.os }}-${{ runner.arch }}"',
    'tar -xOf "$RUNNER_TEMP/$name.tar.gz" "$name/bin/mx" | cmp target/release/mx -'
  ]
host = jobs.fetch("host-e2e")
abort "Missing private host proof" unless host.fetch("steps").any? { |step|
  !step["if"] && step["run"].to_s.include?("bash crates/multplx-host/tests/host_e2e.sh | tee") &&
    step["run"].include?("grep -Fx 'MX_HOST_E2E ok'") && step["run"].include?("set -euo pipefail")
}
standalone = jobs.fetch("mac-distribution")
abort "Missing standalone Mac checks" unless standalone["runs-on"] == "macos-latest" && standalone.fetch("steps").any? { |step|
  !step["if"] && step["run"].to_s.include?("git clone ") &&
    step["run"].lines.map(&:strip).last(2) == %w[./macos/build.sh ./macos/test-bundle.sh]
}
# A matrix is a single dependency in needs. Require every native test shard.
native = jobs.fetch("mac-app")
abort "Incomplete native UI gate" unless native.dig("strategy", "matrix") == { "ui" => %w[workspace-1 workspace-2 chat] } &&
  !native["continue-on-error"] && native.fetch("steps").any? { |step|
    step["id"] == "native_ui" && step["if"] == "${{ !cancelled() && steps.mac_build.outcome == 'success' }}" &&
      step["run"].to_s.start_with?('./macos/test-ui.sh --suite "${{ matrix.ui }}" ')
  }
abort "Missing signed coverage build" unless native.fetch("steps").any? { |step|
  !step["if"] && step["id"] == "mac_build" && step["run"] == "./macos/build.sh --ui-coverage"
}
abort "Missing packaged Swift tests" unless native.fetch("steps").one? { |step|
  step["id"] == "swift_tests" && step["if"] == "matrix.ui == 'workspace-1'" &&
    step["run"].to_s.start_with?("./macos/test-bundle.sh --swift-tests macos/dist/coverage/Multplx.app ")
}
native_steps = native.fetch("steps")
after_tests = native_steps.index { |step| step["id"] == "swift_tests" } + 1
diagnostic, upload = native_steps.values_at(after_tests, after_tests + 1)
abort "Expected failure-only Swift diagnostics before XCTest" unless
  diagnostic["id"] == "swift_diagnostic" && diagnostic["if"] == "${{ !cancelled() && steps.swift_tests.outcome == 'failure' }}" &&
  diagnostic["run"] == "python3 -B macos/swift_test_monitor.py --failure-artifact" &&
  upload["uses"] == "actions/upload-artifact@v4" && upload["if"] == "${{ !cancelled() && steps.swift_diagnostic.outcome == 'success' }}" &&
  upload.dig("with", "path") == '${{ runner.temp }}/swiftpm-failure.json' &&
  upload.dig("with", "name") == 'swiftpm-failure-attempt-${{ github.run_attempt }}'
abort "Missing Swift coverage gate" unless jobs["swift-coverage"]["needs"] == "mac-app" &&
  jobs["swift-coverage"].fetch("steps").any? { |step|
    !step["if"] && step["shell"] == "bash" && step["run"].to_s.start_with?("python3 macos/swift_coverage.py check ")
  }
host_harness = "crates/multplx-host/tests/host_e2e.sh"
host_script = File.read(host_harness).gsub(/\\\n\s*/, "")
coverage = File.read("ci/rust-coverage")
measurement = jobs.fetch("rust-coverage")
abort "Missing Rust coverage gate" unless measurement.dig("env", "RUSTUP_TOOLCHAIN") == "1.99.1" &&
  measurement.dig("env", "CARGO_PROFILE_DEV_DEBUG") == "0" &&
  measurement.fetch("steps").any? { |step|
    !step["if"] && step["id"] == "coverage" && step["run"] == "bash ci/rust-coverage" &&
    coverage.include?("export RUSTUP_TOOLCHAIN=1.99.1 CARGO_PROFILE_DEV_DEBUG=0") &&
    coverage.include?("cargo-llvm-cov 0.8.7") &&
    coverage.include?("python3 ci/coverage_probe.py --require-host") &&
    coverage.include?("cargo llvm-cov report --locked --failure-mode any") &&
    coverage.include?("cargo llvm-cov --locked --workspace --all-targets --no-report") &&
    coverage.include?("set -euo pipefail") && coverage.include?("bash #{host_harness} --coverage | tee") &&
    coverage.include?("grep -Fx 'MX_HOST_E2E coverage ok'") &&
    host_script.include?("runner=(cargo llvm-cov --locked --no-report)") &&
    host_script.include?('"${runner[@]}" -p multplx-host --features host-fixtures --test host_e2e -- --include-ignored --test-threads=1') &&
    coverage.strip.end_with?("--fail-under-lines 93")
}
abort "Missing UI result check" unless native.fetch("steps").any? { |step|
  step["run"].to_s.include?('python3 macos/check-ui-results.py "${{ matrix.ui }}"')
}
abort "Missing gate test" unless jobs.fetch("invariants").fetch("steps").any? { |step| step["run"] == "ruby packaging/homebrew/test-gate.rb" }

gate = "success() && !cancelled() && github.event_name == 'push' && github.repository == 'KashyapTan/Multplx' && github.ref == 'refs/heads/main'"
publication.each do |name|
  abort "Unsafe publication condition on #{name}" unless jobs.fetch(name)["if"] == gate
end
abort "CLI uploads must follow the bottle tests" unless jobs["publish-platform"]["needs"] == "homebrew"
abort "Public release must follow verified uploads" unless jobs["release-homebrew"]["needs"] == %w[homebrew publish-platform]
abort "Tap must follow verified release" unless jobs["publish-homebrew"]["needs"] == %w[homebrew release-homebrew]

# This is the complete list of test diagnostics that can leave a runner early.
diagnostics = %w[
  multplx-swift-unit.json multplx-swift-coverage.json
  multplx-native-ui.xcresult multplx-native-ui-tests.json
  multplx-native-ui-attachments rust-coverage-failure
  mx-test/mx-test-timing-aggregate.json
  mx-test/mx-test-timing-portable-parallel-1.json mx-test/mx-test-timing-portable-parallel-2.json
  mx-test/mx-test-timing-portable-serial.json
].push('multplx-swift-${{ matrix.ui }}.json').map { |path| '${{ runner.temp }}/' + path }
jobs.each do |name, job|
  next if %w[homebrew publish-platform].include?(name)
  job.fetch("steps", []).each do |step|
    next unless step["uses"].to_s.start_with?("actions/upload-artifact@")
    paths = step.fetch("with").fetch("path").lines.map(&:strip)
    next if name == "mac-app" && step.equal?(upload)
    abort "Unexpected upload in #{name}" unless (paths - diagnostics).empty?
  end
end
steps = main.fetch("steps")
abort "Main must exercise the same bottle as PRs" unless jobs["homebrew-pr"]["steps"] == steps.values_at(0, 2, 3)
abort "Main gate must precede bottle checks" unless steps[1]["run"] == "ruby packaging/homebrew/test-gate.rb --check-results"
abort "Expected a verified bottle before the only upload" unless steps.size == 5 &&
  steps[3]["run"] == "packaging/homebrew/check.sh" && steps[3]["id"] == "package" &&
  steps.last["if"] == "success() && !cancelled() && steps.package.outcome == 'success'" &&
  steps.take(4).none? { |step| step["if"] || step["continue-on-error"] }

cli = jobs["publish-platform"].fetch("steps")
abort "Each CLI archive must be verified before upload" unless cli[1]["run"].lines.map(&:strip).last == selection &&
  cli[-2]["run"] == "packaging/verify-platform.sh" &&
  cli[-2]["id"] == "verify_cli" && cli.last["if"] == "success() && !cancelled() && steps.verify_cli.outcome == 'success'" &&
  cli[0...-1].none? { |step| step["if"] || step["continue-on-error"] || step["uses"].to_s.start_with?("actions/upload-artifact@") }

def green?(tests, needs)
  needs.keys.sort == tests.sort && needs.values.all? { |job| job["result"] == "success" }
end
if ARGV == ["--check-results"]
  abort "Missing or unsuccessful CI lane" unless green?(tests, JSON.parse(ENV.fetch("REQUIRED_RESULTS")))
else
  results = tests.to_h { |name| [name, { "result" => "success" }] }
  abort "All-green CI was rejected" unless green?(tests, results)
  tests.each do |name|
    abort "Missing #{name} allowed" if green?(tests, results.reject { |key, _| key == name })
    %w[cancelled skipped failure].each do |result|
      abort "#{name} #{result} allowed" if green?(tests, results.merge(name => { "result" => result }))
    end
  end
end
puts "Verified #{tests.size} required jobs and the upload gate"
