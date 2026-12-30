# Exercise the rendered lifecycle without Homebrew, signing or Launch Services.
require "fileutils"
require "tmpdir"

class LaunchGuard
  def cask(token, &block)
    raise "Unexpected cask" unless token == "multplx-app"
    instance_eval(&block)
  end

  %i[version sha256 url name desc homepage depends_on container app].each do |key|
    define_method(key) { |*| }
  end

  def preflight_steps
    yield
  end

  # Only the compiler and initial bundle construction live in this block.
  def unless_path_exists(path)
    raise "Unexpected build guard" unless path == "Multplx (Homebrew).app"
  end

  def postflight_steps
    @record = yield
  end

  def uninstall_preflight_steps
    @guard = yield
  end

  def run(tool, args:, stdout_path: nil)
    @restore = [tool, args] if args[3] == "multplx-restore"
    [tool, args, stdout_path]
  end

  def initialize(template, apps, stage)
    instance_eval(File.read(template), template)
    stat, args, receipt = @record
    raise "Unexpected receipt" unless stat == "/usr/bin/stat" && receipt == "launcher-inode" &&
                                      args == ["-f", "%i", "{{appdir}}/Multplx (Homebrew).app"]
    @receipt = File.join(stage, receipt)
    @app = File.join(apps, "Multplx (Homebrew).app")
    @paths = { "{{appdir}}" => apps, "{{staged_path}}" => stage }
    @check = command(@guard, %w[{{appdir}} {{staged_path}}])
    @prepare = command(@restore, %w[{{staged_path}}])
  end

  def command(step, paths)
    tool, args = step
    raise "Expected literal paths" unless tool == "/bin/sh" && args[0..1] == ["-eu", "-c"] && args.drop(4) == paths
    script = args.fetch(2)
    raise "Missing signature check" unless script.include?('/usr/bin/codesign --verify --strict "$app"')
    script = script.sub('/usr/bin/codesign --verify --strict "$app"', '[ ! -f "$app/damaged" ]')
    # Simulate a different receipt owner without changing file permissions.
    script = script.gsub('/bin/test -O ', 'owned ')
    script = 'owned() { [ ! -e "$1.foreign" ] && /bin/test -O "$1"; }' + "\n" + script
    script = script.sub('/usr/bin/stat -f "%i"', '/usr/bin/stat -c "%i"') unless RUBY_PLATFORM.include?("darwin")
    [tool, "-eu", "-c", script, args.fetch(3), *@paths.values_at(*paths)]
  end

  def prepare(expected, label)
    raise "Incorrect preflight for #{label}" unless system(*@prepare, out: File::NULL, err: File::NULL) == expected
  end

  # Homebrew's stdout_path refuses to overwrite an existing file.
  def record
    File.open(@receipt, "wx") { |file| file.puts File.stat(@app).ino }
  end

  def check(expected, label)
    raise "Incorrect launcher ownership decision for #{label}" unless system(*@check, out: File::NULL, err: File::NULL) == expected
  end

  attr_reader :receipt
end

Dir.mktmpdir("multplx-ownership") do |root|
  apps = File.join(root, 'Apps [work]')
  stage = File.join(root, 'Stage $old [1]')
  app = File.join(apps, 'Multplx (Homebrew).app')
  backup = File.join(stage, File.basename(app))
  saved = File.join(root, 'saved')
  binary = File.join(app, 'Contents/MacOS/MultplxLauncher')
  guard = LaunchGuard.new(ARGV.fetch(0), apps, stage)
  FileUtils.mkdir_p([apps, stage])
  guard.prepare(true, "fresh installation")
  guard.check(true, "already removed")
  FileUtils.mkdir_p(File.dirname(binary))
  File.write(binary, "fixture")
  FileUtils.cp(binary, File.join(stage, 'signed-launcher'))
  receipt = guard.receipt
  guard.record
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
  guard.prepare(false, "receipt without a backup")
  File.symlink(app, backup)
  guard.prepare(false, "live link to replacement")
  File.unlink(backup)
  guard.check(false, "replacement after refused recovery")
  FileUtils.rm_r(app)
  File.rename(saved, app)

  # Homebrew may preserve the app directory or restore a copy with a new inode.
  %i[retained copied].each do |placement|
    guard.check(true, "before #{placement} rollback")
    FileUtils.cp_r(app, backup)
    File.rename(stage, saved)
    File.symlink(saved, stage)
    guard.check(false, "symlinked stage")
    guard.prepare(false, "symlinked stage")
    File.unlink(stage)
    File.rename(saved, stage)
    FileUtils.touch("#{receipt}.foreign")
    guard.check(false, "foreign receipt owner")
    guard.prepare(false, "foreign receipt owner")
    File.unlink("#{receipt}.foreign")
    old_receipt = File.read(receipt)
    File.rename(receipt, saved)
    File.symlink(saved, receipt)
    guard.check(false, "symlinked receipt")
    guard.prepare(false, "symlinked receipt")
    File.unlink(receipt)
    File.rename(saved, receipt)
    File.write(receipt, old_receipt + "foreign data\n")
    guard.prepare(false, "malformed receipt")
    File.write(receipt, old_receipt)
    proof = File.join(stage, "signed-launcher")
    File.rename(proof, saved)
    File.symlink(saved, proof)
    guard.check(false, "symlinked executable proof")
    guard.prepare(false, "symlinked executable proof")
    File.unlink(proof)
    File.rename(saved, proof)
    FileUtils.touch(File.join(backup, "damaged"))
    guard.prepare(false, "damaged backup")
    File.unlink(File.join(backup, "damaged"))
    backed_up = File.join(backup, "Contents/MacOS/MultplxLauncher")
    File.rename(backed_up, saved)
    File.symlink(saved, backed_up)
    guard.prepare(false, "symlinked backup executable")
    File.unlink(backed_up)
    File.rename(saved, backed_up)
    File.write(backed_up, "foreign")
    guard.prepare(false, "substituted backup")
    FileUtils.cp(binary, backed_up)
    raise "Lost ownership proof" unless File.read(receipt) == old_receipt

    File.rename(app, saved)
    guard.prepare(true, "restored staged bundle")
    if placement == :retained
      File.rename(saved, app)
    else
      FileUtils.cp_r(backup, app)
      raise "Expected a new directory" if File.identical?(saved, app)
    end
    FileUtils.rm_r(backup)
    guard.record
    guard.check(true, "subsequent removal after #{placement} rollback")
  end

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
