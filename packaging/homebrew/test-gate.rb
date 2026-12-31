# Verify the dependency graph in CI and recheck actual outcomes before a main build.
require "json"
require "yaml"

workflow = YAML.safe_load(File.read(".github/workflows/ci.yml"), aliases: true)
jobs = workflow.fetch("jobs")
abort "CI must default to read-only" unless workflow["permissions"] == { "contents" => "read" }
# Psych in YAML 1.1 mode parses the plain "on" key as true.
triggers = workflow.fetch("on") { workflow.fetch(true) }
abort "Unexpected CI trigger" unless triggers == { "push" => { "branches" => ["main"] }, "pull_request" => nil, "workflow_dispatch" => nil }
publication = %w[homebrew publish-platform release-homebrew publish-homebrew]
tests = jobs.keys - publication - ["verified"]
main = jobs.fetch("homebrew")
abort "Every CI job must gate the bottle upload" unless jobs.fetch("verified").fetch("needs").sort == tests.sort
# If a job is removed from both jobs and needs, a dynamic comparison alone
# would allow the smaller graph to pass.
required = %w[
  plan homebrew-pr mac-app mac-app-tail swift-coverage host-e2e
  rust rust-release rust-advisories rust-coverage test-coverage invariants
  tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-serial tests-timing-aggregate
]
abort "Missing checks: #{required - tests}" unless (required - tests).empty?
abort "Compatibility package must be manual" unless jobs.fetch("homebrew-pr")["if"] == "github.event_name == 'workflow_dispatch'"
jobs.each do |name, job|
  abort "Failure ignored in #{name}" if job["continue-on-error"] || job.fetch("steps").any? { |step| step["continue-on-error"] }
  if name == "plan"
    abort "Unexpected planner permissions" unless job["permissions"] == {
      "contents" => "read", "actions" => "read", "pull-requests" => "read"
    }
  elsif name == "release-homebrew"
    abort "Unexpected release permissions" unless job["permissions"] == { "contents" => "write" }
  else
    abort "Unexpected permissions on #{name}" if job["permissions"]
  end
  unless %w[plan release-homebrew publish-homebrew].include?(name)
    abort "Unexpected credentials in #{name}" if job["environment"] || job.to_json.match?(/secrets(?:\.|\[)|github\.token/i)
  end
  job.fetch("steps").each do |step|
    next unless step["uses"].to_s.start_with?("actions/checkout@")
    abort "Persisted credentials in #{name}" unless step.dig("with", "persist-credentials") == false
  end
end

%w[rust rust-release host-e2e publish-platform].each do |name|
  abort "Missing platform in #{name}" unless jobs[name]["runs-on"] == '${{ matrix.os }}' &&
    jobs[name].dig("strategy", "fail-fast") == false &&
    jobs[name].dig("strategy", "matrix") == { "os" => (name != "publish-platform" ? '${{ fromJSON(needs.plan.outputs.hosts) }}' : %w[ubuntu-latest macos-latest]) }
end
debug = jobs.fetch("rust").fetch("steps")
release = jobs.fetch("rust-release").fetch("steps")
abort "Rust test and package setup diverged" unless debug.take(5) == release.take(5) &&
  release.first["id"] == "source" && release.first["uses"] == "actions/checkout@v6"
abort "Missing required Rust checks" unless debug.drop(5).map { |step| step["run"] } == [
  "cargo fmt --all -- --check",
  "cargo clippy --locked --workspace --all-targets --all-features -- -D warnings",
  "cargo test --locked --workspace"
] && debug.drop(5).none? { |step| step["if"] }
selection = "cargo build --release --workspace --locked --bin mx"
abort "Missing Rust release checks" unless release.size == 13 &&
  release[5, 5].none? { |step| step["if"] } &&
  release[5]["run"] == "cargo build --release --workspace --locked" &&
  release[6]["run"] == "packaging/verify-platform.sh" &&
  release[7]["run"].include?("cmp .pi/extensions/mx-native-chat.ts -") &&
  release[8]["run"] == "target/release/mx test-run --family pure-contract-unit --jobs auto" &&
  release[9]["id"] == "relink" && release[9]["run"].lines.map(&:strip).reject { |line| line.start_with?("#") } == [
    "set -euo pipefail",
    "cargo clean --release --locked -p multplx-cli", "test ! -e target/release/mx",
    selection, 'name="multplx-${{ runner.os }}-${{ runner.arch }}"',
    'tar -xOf "$RUNNER_TEMP/$name.tar.gz" "$name/bin/mx" | cmp target/release/mx -'
  ]
mac_only = "runner.os == 'macOS'"
node, chrome, pi = release.last(3)
abort "Missing Mac Pi compatibility checks" unless
  node["id"] == "pi_node" && node["if"] == "${{ !cancelled() && runner.os == 'macOS' && steps.source.outcome == 'success' }}" &&
  chrome["id"] == "pi_tools" && chrome["if"] == "${{ !cancelled() && steps.pi_node.outcome == 'success' }}" &&
  pi["if"] == "${{ !cancelled() && steps.pi_tools.outcome == 'success' }}" &&
  pi.dig("env", "CLI_VERIFIED") == "${{ steps.relink.outcome }}" &&
  node["uses"] == "actions/setup-node@v6" && node.dig("with", "node-version") == "24.14.1" &&
  chrome.fetch("run").include?("brew install --cask google-chrome") &&
  pi.fetch("run").lines.map(&:strip).reject { |line| line.start_with?("#") } == [
    "set -euo pipefail", 'if [[ $CLI_VERIFIED != success ]]; then', 'clone="$RUNNER_TEMP/pi-source"',
    'git clone --no-hardlinks --no-checkout "$GITHUB_WORKSPACE" "$clone"', 'cd "$clone"',
    'git checkout --detach "$GITHUB_SHA"', 'test "$(git rev-parse HEAD)" = "$GITHUB_SHA"',
    selection, "fi", "bash ci/mac-pi"
  ] && File.read("ci/mac-pi").lines.map(&:strip).reject { |line| line.start_with?("#") } == [
    "set -euo pipefail", 'fixture=$(mktemp -d "$RUNNER_TEMP/multplx-pi.XXXXXXXX")',
    %q{trap 'rm -rf "$fixture"' EXIT}, "pids=()", "for version in 0.81.1 1.9.0; do",
    "(", 'prefix="$fixture/$version"', 'mkdir -p "$prefix"',
    'npm install --ignore-scripts --no-audit --no-fund --prefix "$prefix" "@earendil-works/pi-coding-agent@$version"',
    'export PATH="$prefix/node_modules/.bin:$PATH"', 'test "$(pi --version)" = "$version"',
    "target/release/mx test-run tests/mx-calm-pi-extension.test.sh", 'if [[ $version == 1.9.0 ]]; then',
    "python3 macos/Tests/Fixtures/pi-native-controls.py",
    "MX_MAC_PI_MCP_FIXTURE=1 python3 macos/Tests/Fixtures/pi-native-controls.py",
    "else", "MX_MAC_PI_LEGACY_FIXTURE=1 python3 macos/Tests/Fixtures/pi-native-controls.py", "fi",
    ') >"$fixture/$version.log" 2>&1 &', 'pids+=("$!")', "done", "status=0",
    'for pid in "${pids[@]}"; do wait "$pid" || status=1; done',
    'cat "$fixture/0.81.1.log" "$fixture/1.9.0.log"', 'exit "$status"'
  ]

source, lsof, standalone, host = jobs.fetch("host-e2e").fetch("steps")
abort "Missing host sources or Linux tools" unless source == release.first && lsof["id"] == "lsof" &&
  lsof["if"] == "runner.os == 'Linux'" && lsof.fetch("run").include?("test -x /usr/bin/lsof")
abort "Missing standalone Mac checks" unless standalone["id"] == "standalone" && standalone["if"] == mac_only &&
  standalone.fetch("run").lines.map(&:strip) == [
    "set -euo pipefail", 'clone="$RUNNER_TEMP/Multplx"',
    'git clone --no-hardlinks --no-checkout "$GITHUB_WORKSPACE" "$clone"', 'cd "$clone"',
    'git checkout --detach "$GITHUB_SHA"', 'test "$(git rev-parse HEAD)" = "$GITHUB_SHA"',
    "./macos/build.sh", "./macos/test-bundle.sh"
  ]
abort "Missing private host proof" unless
  host["if"] == "${{ !cancelled() && steps.source.outcome == 'success' && (runner.os == 'macOS' || steps.lsof.outcome == 'success') }}" &&
  host.dig("env", "STANDALONE_VERIFIED") == "${{ steps.standalone.outcome }}" &&
  host.fetch("run").lines.map(&:strip).reject { |line| line.start_with?("#") } == [
    "set -euo pipefail", 'if [[ $RUNNER_OS == macOS && $STANDALONE_VERIFIED == success ]]; then', 'cd "$RUNNER_TEMP/Multplx"',
    'test "$(git rev-parse HEAD)" = "$GITHUB_SHA"',
    'git diff --quiet HEAD', 'export CARGO_TARGET_DIR="$PWD/target" MACOSX_DEPLOYMENT_TARGET=14.0',
    'else', 'export CARGO_TARGET_DIR="$RUNNER_TEMP/host-e2e"', 'fi',
    'bash crates/multplx-host/tests/host_e2e.sh | tee "$RUNNER_TEMP/host-e2e.log"',
    %q{grep -Fx 'MX_HOST_E2E ok' "$RUNNER_TEMP/host-e2e.log"}
  ]

# Both matrix groups must run identical checks on every signed shard.
native = jobs.fetch("mac-app")
tail = jobs.fetch("mac-app-tail")
abort "Incomplete native UI gate" unless native["if"] == "github.event_name == 'workflow_dispatch'" &&
  native.dig("strategy", "matrix") == { "ui" => %w[workspace-1 chat] } &&
  tail.dig("strategy", "matrix") == { "ui" => %w[workspace-2] } && tail["if"] == "${{ !cancelled() && github.event_name == 'workflow_dispatch' }}" &&
  [native, tail].all? { |job| job["runs-on"] == "macos-latest" && job.dig("strategy", "fail-fast") == false } &&
  tail["steps"] == native["steps"] && tail["env"] == native["env"] &&
  !native["continue-on-error"] && native.fetch("steps").any? { |step|
    step["id"] == "native_ui" && step["if"] == "${{ !cancelled() && steps.mac_build.outcome == 'success' }}" &&
      step["run"].to_s.start_with?('./macos/test-ui.sh --suite "${{ matrix.ui }}" ')
  }
abort "Missing signed coverage build" unless native.fetch("steps").any? { |step|
  !step["if"] && step["id"] == "mac_build" && step["run"] == "./macos/build.sh --ui-coverage"
}
abort "Missing packaged Swift tests" unless native.fetch("steps").one? { |step|
  step["id"] == "swift_tests" && step["if"] == "matrix.ui == 'chat'" &&
    step["run"].to_s.start_with?("./macos/test-bundle.sh --swift-tests macos/dist/coverage/Multplx.app ")
}
native_steps = native.fetch("steps")
["./macos/lint.sh", "python3 -B macos/test_ui_harness.py"].each do |command|
  checks = native_steps.select { |step| step["run"] == command }
  abort "Missing native Swift checks" unless checks.one? && checks.first["if"] == "matrix.ui == 'chat'"
end
after_tests = native_steps.index { |step| step["id"] == "swift_tests" } + 1
diagnostic, upload = native_steps.values_at(after_tests, after_tests + 1)
abort "Expected failure-only Swift diagnostics before XCTest" unless
  diagnostic["id"] == "swift_diagnostic" && diagnostic["if"] == "${{ !cancelled() && steps.swift_tests.outcome == 'failure' }}" &&
  diagnostic["run"] == "python3 -B macos/swift_test_monitor.py --failure-artifact" &&
  upload["uses"] == "actions/upload-artifact@v4" && upload["if"] == "${{ !cancelled() && steps.swift_diagnostic.outcome == 'success' }}" &&
  upload.dig("with", "path") == '${{ runner.temp }}/swiftpm-failure.json' &&
  upload.dig("with", "name") == 'swiftpm-failure-attempt-${{ github.run_attempt }}'
abort "Missing Swift coverage gate" unless jobs["swift-coverage"]["needs"] == %w[mac-app mac-app-tail] &&
  jobs["swift-coverage"]["if"] == "${{ !cancelled() && needs.mac-app.result == 'success' && needs.mac-app-tail.result == 'success' }}" &&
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

verified = jobs.fetch("verified")
abort "Missing verification gate" unless verified["if"] == '${{ !cancelled() }}' &&
  verified["name"] == '${{ needs.plan.outputs.label }}' &&
  verified["steps"].last["run"] == "ruby packaging/homebrew/test-gate.rb --check-results" &&
  verified["steps"].last.dig("env", "REQUIRED_RESULTS") == '${{ toJSON(needs) }}' &&
  verified["steps"].none? { |step| step["if"] }
{
  "homebrew" => "verified", "publish-platform" => "verified",
  "release-homebrew" => %w[homebrew publish-platform],
  "publish-homebrew" => %w[homebrew release-homebrew]
}.each do |name, dependencies|
  checks = Array(dependencies).map { |job| "needs.#{job}.result == 'success'" }.join(" && ")
  gate = "${{ !cancelled() && #{checks} && github.event_name == 'push' && github.repository == 'KashyapTan/Multplx' && github.ref == 'refs/heads/main' }}"
  abort "Unsafe publication condition on #{name}" unless jobs[name]["if"] == gate && jobs[name]["needs"] == dependencies
end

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
    next if %w[mac-app mac-app-tail].include?(name) && step.equal?(upload)
    next if name == "test-coverage" && step["id"] == "share" && paths == ["target/release/mx"] &&
      step.dig("with", "retention-days") == 1 && step["if"] == "needs.plan.outputs.portable == 'true'"
    abort "Unexpected upload in #{name}" unless (paths - diagnostics).empty?
  end
end
steps = main.fetch("steps")
abort "Main must exercise the same bottle as PRs" unless jobs["homebrew-pr"]["steps"] == steps.take(3)
abort "Expected a verified bottle before the only upload" unless steps.size == 4 &&
  steps[2]["run"] == "packaging/homebrew/check.sh" && steps[2]["id"] == "package" &&
  steps.last["if"] == "success() && !cancelled() && steps.package.outcome == 'success'" &&
  steps.take(3).none? { |step| step["if"] || step["continue-on-error"] }

cli = jobs["publish-platform"].fetch("steps")
abort "Each CLI archive must be verified before upload" unless cli[1]["run"].lines.map(&:strip).last == selection &&
  cli[-2]["run"] == "packaging/verify-platform.sh" &&
  cli[-2]["id"] == "verify_cli" && cli.last["if"] == "success() && !cancelled() && steps.verify_cli.outcome == 'success'" &&
  cli[0...-1].none? { |step| step["if"] || step["continue-on-error"] || step["uses"].to_s.start_with?("actions/upload-artifact@") }

def green?(tests, needs, event)
  return false unless needs.keys.sort == tests.sort && needs.dig("plan", "result") == "success"
  plan = needs.fetch("plan").fetch("outputs")
  return false unless %w[reuse swift rust portable].all? { |key| %w[true false].include?(plan[key]) }
  reuse = plan["reuse"] == "true"
  return false if reuse && event != "push"
  manual = event == "workflow_dispatch"
  hosts = manual ? %w[ubuntu-latest macos-latest] : ["ubuntu-latest"]
  return false unless JSON.parse(plan.fetch("hosts")) == hosts
  skipped = manual ? [] : %w[homebrew-pr mac-app mac-app-tail swift-coverage]
  return false if event != "pull_request" && (plan["rust"] != "true" || plan["portable"] != "true")
  return false if plan["rust"] == "false" && plan["portable"] == "true"
  skipped += %w[rust rust-release rust-advisories rust-coverage host-e2e] if plan["rust"] == "false"
  skipped += %w[tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-serial tests-timing-aggregate] if plan["portable"] == "false"
  skipped = tests - ["plan"] if reuse
  needs.all? { |key, job| job["result"] == (skipped.include?(key) ? "skipped" : "success") }
end
if ARGV == ["--check-results"]
  abort "Missing or unsuccessful CI lane" unless green?(tests, JSON.parse(ENV.fetch("REQUIRED_RESULTS")), ENV.fetch("GITHUB_EVENT_NAME"))
else
  [["push", false], ["push", true], ["pull_request", false], ["workflow_dispatch", false],
   ["pull_request", false, true, true], ["pull_request", false, false, true]].each do |event, reuse, omit_rust, omit_portable|
    manual = event == "workflow_dispatch"
    results = tests.to_h { |name| [name, { "result" => "success" }] }
    %w[rust rust-release rust-advisories rust-coverage host-e2e].each { |name| results[name]["result"] = "skipped" } if omit_rust
    %w[tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-serial tests-timing-aggregate].each { |name| results[name]["result"] = "skipped" } if omit_portable
    results["plan"]["outputs"] = { "rust" => (!omit_rust).to_s, "portable" => (!omit_portable).to_s, "reuse" => reuse.to_s, "swift" => "true",
      "hosts" => (manual ? %w[ubuntu-latest macos-latest] : ["ubuntu-latest"]).to_json }
    %w[homebrew-pr mac-app mac-app-tail swift-coverage].each { |name| results[name]["result"] = "skipped" } unless manual
    tests.each { |name| results[name]["result"] = "skipped" if reuse && name != "plan" }
    abort "Valid plan rejected" unless green?(tests, results, event)
    tests.each do |name|
      abort "Missing #{name} allowed" if green?(tests, results.reject { |key, _| key == name }, event)
      %w[cancelled skipped failure success].each do |result|
        next if results[name]["result"] == result
        abort "Unexpected #{name} #{result} allowed" if green?(tests, results.merge(name => { "result" => result }), event)
      end
    end
  end
end
puts "Verified #{tests.size} required jobs and the upload gate"
