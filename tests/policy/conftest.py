"""Shared helpers for repository policy tests: they read the files git would commit."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]


def repo_files() -> list[Path]:
    out = subprocess.run(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return [ROOT / n for n in out.split("\0") if n and (ROOT / n).is_file()]


def is_shell_script(path: Path) -> bool:
    if path.suffix == ".sh" or (path.name == "install" and path.parent.parent.name == "installers"):
        return True
    try:
        first = path.read_text(encoding="utf-8", errors="replace").splitlines()[:1]
    except OSError:
        return False
    return bool(first) and first[0].startswith("#!") and ("bash" in first[0] or first[0].endswith("sh"))


@pytest.fixture(scope="session")
def files() -> list[Path]:
    return repo_files()


@pytest.fixture(scope="session")
def shell_scripts(files: list[Path]) -> list[Path]:
    return [f for f in files if is_shell_script(f) and "tests/bats" not in f.as_posix()]
