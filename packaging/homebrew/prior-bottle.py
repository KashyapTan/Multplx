"""Use the parent release only when the tap pins its exact commit, platform and digest."""
import hashlib
from pathlib import Path
import re
import subprocess
import sys


def fetch(url, target):
    return subprocess.run(["curl", "--proto", "=https", "--proto-redir", "=https", "--fail",
                           "--silent", "--show-error", "--location", "--retry", "2", "--max-time", "90",
                           url, "-o", target]).returncode == 0


def prepare(folder, root, revision, version, tag):
    tap = folder / "published.rb"
    if not fetch("https://raw.githubusercontent.com/KashyapTan/homebrew-multplx/tap/Formula/multplx.rb", tap):
        return False
    # Never execute downloaded Ruby. Render the reviewed template using validated fields.
    formula = tap.read_text()
    url = f"https://github.com/KashyapTan/Multplx/releases/download/brew-{revision}"
    if f'    root_url "{url}"' not in formula.splitlines() or f'  version "{version}"' not in formula.splitlines():
        return False
    source = re.search(r'^  sha256 "([0-9a-f]{64})"$', formula, re.M)
    bottle = re.search(r'^    sha256 (?:cellar: :(any|any_skip_relocation), )?' +
                       re.escape(tag) + r': "([0-9a-f]{64})"$', formula, re.M)
    if not source or not bottle:
        return False
    cellar, checksum = bottle.groups()
    filename = f"multplx-{version}.{tag}.bottle.tar.gz"
    archive = folder / "http" / filename
    if not fetch(f"{url}/{filename}", archive):
        return False
    if hashlib.sha256(archive.read_bytes()).hexdigest() != checksum:
        raise ValueError("Published bottle checksum mismatch")
    template = subprocess.check_output(["packaging/homebrew/formula.sh", source[1], tag, checksum,
                                        cellar or "/opt/homebrew/Cellar"], text=True)
    template = re.sub(r'^  version .*$', f'  version "{version}"', template, flags=re.M)
    template = re.sub(r'^    root_url .*$', f'    root_url "{root}"', template, flags=re.M)
    template = re.sub(r'/archive/[0-9a-f]{40}\.tar\.gz', f'/archive/{revision}.tar.gz', template)
    previous = folder / "previous"
    previous.mkdir()
    (previous / "formula.rb").write_text(template)
    (previous / "filename").write_text(filename + "\n")
    return True


if __name__ == "__main__":
    folder = Path(sys.argv[1])
    commit = subprocess.check_output(["git", "rev-parse", "HEAD^1"], text=True).strip()
    number = subprocess.check_output(["git", "rev-list", "--first-parent", "--count", "HEAD^1"], text=True).strip()
    if not prepare(folder, sys.argv[2], commit, number, sys.argv[3]):
        print("No compatible published parent. Building the upgrade fixture locally.")
