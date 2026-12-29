# Exercise the rendered cask's exact removal guard without Homebrew or Launch Services.
require "fileutils"
require "tmpdir"

class LaunchGuard
  def cask(token, &block)
    raise "Unexpected cask" unless token == "multplx-app"
    instance_eval(&block)
  end

  %i[version sha256 url name desc homepage depends_on container app preflight_steps].each do |key|
    define_method(key) { |*| }
  end

  def postflight_steps
    @record = yield
  end

  def uninstall_preflight_steps
    @guard = yield
  end

  def run(tool, args:, stdout_path: nil)
    [tool, args, stdout_path]
  end

  def initialize(template, apps, stage)
    instance_eval(File.read(template), template)
    stat, args, @receipt = @record
    raise "Unexpected receipt" unless stat == "/usr/bin/stat" &&
                                      args == ["-f", "%i", "{{appdir}}/Multplx (Homebrew).app"]
    tool, args = @guard
    raise "Expected literal paths" unless tool == "/bin/sh" && args[0..1] == ["-eu", "-c"] &&
                                          args.last(2) == ["{{appdir}}", "{{staged_path}}"]
    script = args.fetch(2)
    raise "Missing signature check" unless script.include?('/usr/bin/codesign --verify --strict "$app"')
    script = script.sub('/usr/bin/codesign --verify --strict "$app"', '[ ! -f "$app/damaged" ]')
    script = script.sub('/usr/bin/stat -f "%i"', '/usr/bin/stat -c "%i"') unless RUBY_PLATFORM.include?("darwin")
    @command = [tool, "-eu", "-c", script, args.fetch(3), apps, stage]
  end

  def check(expected, label)
    raise "Incorrect launcher ownership decision for #{label}" unless system(*@command, out: File::NULL, err: File::NULL) == expected
  end

  attr_reader :receipt
end

Dir.mktmpdir("multplx-ownership") do |root|
  apps = File.join(root, 'Apps [work]')
  stage = File.join(root, 'Stage $old [1]')
  app = File.join(apps, 'Multplx (Homebrew).app')
  saved = File.join(root, 'saved')
  binary = File.join(app, 'Contents/MacOS/MultplxLauncher')
  guard = LaunchGuard.new(ARGV.fetch(0), apps, stage)
  FileUtils.mkdir_p([apps, stage])
  guard.check(true, "already removed")
  FileUtils.mkdir_p(File.dirname(binary))
  File.write(binary, "fixture")
  FileUtils.cp(binary, File.join(stage, 'signed-launcher'))
  receipt = File.join(stage, guard.receipt)
  File.write(receipt, "#{File.stat(app).ino}\n")
  guard.check(true, "installed bundle")
  File.rename(apps, saved)
  File.symlink(saved, apps)
  guard.check(false, "symlinked Applications folder")
  File.unlink(apps)
  File.rename(saved, apps)
  File.rename(app, saved)
  File.symlink(saved, app)
  guard.check(false, "symlink to original")
  File.unlink(app)
  File.symlink(File.join(root, "missing"), app)
  guard.check(false, "broken link")
  File.unlink(app)
  FileUtils.cp_r(saved, app)
  guard.check(false, "unowned byte-identical replacement")
  File.write(receipt, "#{File.stat(app).ino}\n")
  guard.check(true, "rollback with refreshed receipt")
  FileUtils.touch(File.join(app, "damaged"))
  guard.check(false, "invalid signature")
  File.unlink(File.join(app, "damaged"))
  File.write(binary, "foreign")
  guard.check(false, "changed executable")
  File.write(binary, "fixture")
  File.unlink(receipt)
  guard.check(false, "missing receipt")
  puts "Verified literal Applications paths, replaced launchers and rollback ownership"
end
