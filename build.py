#!/usr/bin/env python3
"""Package extension/ as an installable Aseprite extension.

An .aseprite-extension file is a zip with package.json at its root.
Usage: python build.py
Output: dist/bitbrain-<version>.aseprite-extension, where <version> is
read from extension/package.json.
"""
import json
import pathlib
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent
SRC = ROOT / "extension"
NAME = "bitbrain"
SKIP_DIRS = {"__pycache__"}
SKIP_SUFFIXES = {".pyc"}


def wanted(path):
    """True for the files that belong in the package."""
    if not path.is_file():
        return False
    rel = path.relative_to(SRC)
    return not (SKIP_DIRS & set(rel.parts)) and path.suffix not in SKIP_SUFFIXES


def main():
    meta = json.loads((SRC / "package.json").read_text(encoding="utf-8"))
    out = ROOT / "dist" / f"{NAME}-{meta['version']}.aseprite-extension"
    out.parent.mkdir(exist_ok=True)
    files = sorted(p for p in SRC.rglob("*") if wanted(p))
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as archive:
        for path in files:
            archive.write(path, path.relative_to(SRC).as_posix())
    print(f"{out.relative_to(ROOT).as_posix()}: {len(files)} files")


if __name__ == "__main__":
    main()
