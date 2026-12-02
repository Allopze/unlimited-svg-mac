"""Copy only locked installed wheel files when reusing a local build environment."""
import importlib.metadata
from pathlib import Path
import re
import shutil
import sys

lock, source, target = map(Path, sys.argv[1:])
normalize = lambda name: re.sub(r"[-_.]+", "-", name).lower()
installed = {
    normalize(package.metadata["Name"]): package
    for package in importlib.metadata.distributions(path=[str(source)])
}
target.mkdir(parents=True, exist_ok=True)
for line in lock.read_text().splitlines():
    name, version = line.split("==")
    package = installed.get(normalize(name))
    if package is None or package.version != version:
        raise SystemExit(f"Expected {line} in {source}")
    for item in package.files or ():
        relative = Path(item)
        if ".." in relative.parts or relative.suffix == ".pyc":
            continue
        original = source / relative
        destination = target / relative
        if original.is_file():
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(original, destination)
