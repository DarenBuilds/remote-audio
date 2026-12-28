#!/usr/bin/env python3
"""Create an isolated, locally named source copy. Does not sign or launch anything."""
from pathlib import Path
import os
import re
import shutil
import tempfile

root = Path(__file__).resolve().parents[1]
os.chdir(root)
os.umask(0o077)
config = Path("project.local.yml")
if not config.is_file() or config.is_symlink():
    raise SystemExit("Copy project.local.example.yml to project.local.yml and edit the copy.")
text = config.read_text()
def local(name):
    fields = re.findall(r"^" + name + r":[ \t]*([^#\s]+)[ \t]*$", text, re.M)
    if len(fields) != 1:
        raise SystemExit("Missing or repeated field: " + name)
    return fields[0]

new = local("BUNDLE_PREFIX")
team = local("DEVELOPMENT_TEAM")
if not re.fullmatch(r"[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*){2,}", new) or len(new) > 120 or new.startswith(("org.example.", "com.example.")):
    raise SystemExit("Choose your own lower-case reverse DNS prefix, e.g. three words separated by periods.")
if not re.fullmatch(r"[A-Z0-9]{10}", team):
    raise SystemExit("Enter your 10-character development team ID.")
if Path("build").is_symlink():
    raise SystemExit("Use a local build directory.")
Path("build").mkdir(exist_ok=True)
target = Path(tempfile.mkdtemp(prefix="Personal-", dir="build"))
files = [Path(p) for p in ("LICENSE", "project.yml", "scripts/duplex-project.rb", "scripts/build-duplex.sh",
                          "scripts/package-mac.sh", "scripts/build-local.sh")]
for folder in ("Shared", "Mac", "iOS"):
    files += [p for p in Path(folder).rglob("*") if p.is_file() and p.suffix in (".swift", ".png", ".json")]
for p in files:
    if p.is_symlink() or not p.is_file():
        raise SystemExit("Unexpected input: " + str(p))
    dest = target / p
    dest.parent.mkdir(parents=True, exist_ok=True)
    if p.suffix == ".png":
        shutil.copyfile(p, dest)
    else:
        dest.write_text(p.read_text().replace("org.example.remoteaudio", new))
    if p.suffix == ".sh":
        dest.chmod(0o700)
(target / "project.local.yml").write_text("DEVELOPMENT_TEAM: " + team + "\n")
project = (target / "project.yml").read_text()
if any("PRODUCT_BUNDLE_IDENTIFIER: " + new + suffix not in project for suffix in (".phone", ".mac")):
    raise SystemExit("Unexpected bundle settings.")
print(target)
