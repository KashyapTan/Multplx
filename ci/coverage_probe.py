"""Check continuous profiling against per-process coverage before running a Linux gate."""

import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import tempfile


SOURCE = """fn marker() {
    println!("ready");
}
fn main() {
    marker();
    std::io::stdin().read_line(&mut String::new()).unwrap();
}
"""


def run(*args):
    return subprocess.check_output(args, text=True, timeout=30)


def exercise(directory, binaries, pattern, interrupt):
    """Keep all children alive together until they have executed marker()."""
    children = []
    try:
        for binary in binaries:
            for _ in range(3):
                children.append(subprocess.Popen(
                    [binary], cwd=directory, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                    env=dict(os.environ, LLVM_PROFILE_FILE=str(directory / pattern)),
                ))
        for child in children:
            if not select.select([child.stdout], [], [], 10)[0] or child.stdout.readline() != b"ready\n":
                raise RuntimeError(f"coverage child {child.pid} failed to report readiness")
        for index, child in enumerate(children):
            kill = interrupt and index % 3 == 0
            if kill:
                child.kill()
            child.communicate(timeout=10)
            if child.returncode != (-signal.SIGKILL if kill else 0):
                raise RuntimeError(f"unexpected coverage child exit {child.returncode}")
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
                child.wait()


def measure(root, tools, name, pattern, flags, interrupt=False):
    directory = root / name
    directory.mkdir()
    binaries = []
    for label in ("alpha", "beta"):
        binary = directory / label
        run("rustc", "-Cinstrument-coverage", *flags, root / f"{label}.rs", "-o", binary)
        binaries.append(binary)
    exercise(directory, binaries, pattern, interrupt)
    profiles = sorted(directory.glob("*.profraw"))
    if flags:
        ids = {match[1] for path in profiles
               if (match := re.fullmatch(r"Multplx-([0-9a-f]{40})-\d+_0\.profraw", path.name))}
        if len(profiles) != 2 or len(ids) != 2:
            raise RuntimeError(f"expected two distinct shared ELF profiles, got {profiles}")
    elif len(profiles) != 6:
        raise RuntimeError(f"expected six per-process profiles, got {profiles}")
    merged = directory / "probe.profdata"
    run(tools / "llvm-profdata", "merge", "-sparse", "--failure-mode=any", *profiles, "-o", merged)
    report = run(tools / "llvm-cov", "export", binaries[0], "-object", binaries[1],
                 "--check-binary-ids", f"-instr-profile={merged}")
    (directory / "report.json").write_text(report)
    data = json.loads(report)["data"][0]
    counts = sorted(function["count"] for function in data["functions"])
    if counts != [3, 3, 3, 3]:
        raise RuntimeError(f"{name} lost coverage from a child, function counts {counts}")
    return sorted(data["files"], key=lambda file: file["filename"])


def require_host(target, workspace):
    # A new profile from the test harness alone cannot prove that the host
    # kept LLVM_PROFILE_FILE when it cleared the child's environment.
    binary = target / "debug/multplx-host"
    try:
        notes = subprocess.check_output(["readelf", "-n", binary], text=True,
                                        env=dict(os.environ, LC_ALL="C"))
    except (OSError, subprocess.CalledProcessError) as exc:
        raise RuntimeError(f"Cannot read host build ID from {binary} with binutils readelf") from exc
    ids = re.findall(r"Build ID: ([0-9a-f]{40})\b", notes)
    if len(ids) != 1:
        raise RuntimeError(f"Expected one SHA-1 build ID in {binary}, got {ids}")
    profiles = set(target.glob(f"Multplx-{ids[0]}-*_0.profraw")) - set(workspace)
    if len(profiles) != 1 or not next(iter(profiles)).stat().st_size:
        raise RuntimeError(f"Expected one fresh host profile for build ID {ids[0]}, got {profiles}")
    print(f"Verified fresh private host coverage for build ID {ids[0]}")


def main(destination, pattern, flags):
    tools = Path(run("rustc", "--print", "target-libdir").strip()).parent / "bin"
    if "--runtime-counter-relocation" not in run("rustc", "-Cllvm-args=--help-hidden"):
        print("Compiler lacks runtime counter relocation", file=sys.stderr)
        return 77
    destination.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(dir=destination)).resolve()
    print(f"Checking Rust profile parity in {root}", flush=True)
    for label in ("alpha", "beta"):
        (root / f"{label}.rs").write_text(SOURCE)
    baseline = measure(root, tools, "baseline", "Multplx-%p-%m.profraw", [])
    continuous = measure(root, tools, "continuous", pattern, flags.split(), interrupt=True)
    if continuous != baseline:
        raise RuntimeError(f"coverage files or line counts differ, inspect {root}/*/report.json")
    print("Continuous profile parity passed for two binaries, six children and two SIGKILLs.")
    return 0


if __name__ == "__main__":
    if sys.argv[1] == "--require-host":
        require_host(Path(sys.argv[2]), map(Path, sys.argv[3:]))
    else:
        sys.exit(main(Path(sys.argv[1]), *sys.argv[2:]))
