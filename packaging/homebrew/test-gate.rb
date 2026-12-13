# Verify the dependency graph in CI and recheck actual outcomes before a main build.
require "json"
require "yaml"

jobs = YAML.safe_load(File.read(".github/workflows/ci.yml"), aliases: true).fetch("jobs")
publication = %w[homebrew publish-platform release-homebrew publish-homebrew]
tests = jobs.keys - publication - ["homebrew-pr"]
main = jobs.fetch("homebrew")
abort "Every CI job must gate the bottle upload" unless main.fetch("needs").sort == tests.sort
abort "Missing Swift or Rust checks" unless (%w[mac-app swift-coverage rust invariants] - tests).empty?
# A matrix is a single dependency in needs. Require both native test suites.
native = jobs.fetch("mac-app")
abort "Incomplete native UI gate" unless native.dig("strategy", "matrix") == { "ui" => %w[workspace chat] } &&
  !native["continue-on-error"] && native.fetch("steps").any? { |step|
    step["id"] == "native_ui" && !step["continue-on-error"] &&
      step["run"].to_s.start_with?('./macos/test-ui.sh --suite "${{ matrix.ui }}" ')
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
  multplx-native-ui-attachments rust-coverage-failure mx-herdr/sessions-before.json
  mx-herdr/default-server.log mx-test/mx-test-timing-aggregate.json mx-test/mx-test-timing-herdr.json
  mx-test/mx-test-timing-portable-parallel-1.json mx-test/mx-test-timing-portable-parallel-2.json
  mx-test/mx-test-timing-portable-serial.json
].push('multplx-swift-${{ matrix.ui }}.json').map { |path| '${{ runner.temp }}/' + path }
jobs.each do |name, job|
  next if %w[homebrew publish-platform].include?(name)
  job.fetch("steps", []).each do |step|
    next unless step["uses"].to_s.start_with?("actions/upload-artifact@")
    paths = step.fetch("with").fetch("path").lines.map(&:strip)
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
abort "Each CLI archive must be verified before upload" unless cli[-2]["run"] == "packaging/verify-platform.sh" &&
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
