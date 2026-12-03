"""Repository rules that hold for every phase (test-strategy.md §4, lessons L-01 and L-02)."""

from __future__ import annotations

import re
from pathlib import Path

from tests.policy.conftest import ROOT

PRIVATE_KEY_NAMES = re.compile(r"(^id_(rsa|ecdsa|ed25519)(\.pub)?$|\.pem$|\.key$)")
STRICT_MODE = re.compile(r"^set -eu(x)?o pipefail$", re.MULTILINE)
# L-01: `cmd | grep -q` (or `| head`) under pipefail turns an early pipe close into a failure
# (Erlang CLIs exit 70 on EPIPE). Capture the output first, then match it.
PIPE_TO_EARLY_EXIT = re.compile(r"\|\s*(grep\s+(-\w*q|--quiet)|head)\b")
# L-02: errexit is suspended inside `( ... ) && x || y`, so such a "test" cannot fail.
VACUOUS_HARNESS = re.compile(r"\(\s*set -e\b[^)]*\)\s*&&")


def rel(path: Path) -> str:
    return path.relative_to(ROOT).as_posix()


def code_lines(path: Path) -> list[tuple[int, str]]:
    return [
        (no, line)
        for no, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
        if not line.lstrip().startswith("#")
    ]


def test_no_private_keys_committed(files: list[Path]) -> None:
    bad = [rel(f) for f in files if PRIVATE_KEY_NAMES.search(f.name)]
    assert bad == []


def test_no_rendered_definitions_committed(files: list[Path]) -> None:
    # Rendered definitions carry password hashes; only templates are committed.
    bad = [rel(f) for f in files if f.name == "definitions.json"]
    assert bad == []


def test_shell_scripts_use_strict_mode(shell_scripts: list[Path]) -> None:
    bad = [rel(f) for f in shell_scripts if not STRICT_MODE.search(f.read_text(encoding="utf-8"))]
    assert bad == [], "every shell script needs `set -euo pipefail` (or -euxo)"


def test_no_pipe_into_grep_q_or_head(shell_scripts: list[Path]) -> None:
    bad = [
        f"{rel(f)}:{no}: {line.strip()}"
        for f in shell_scripts
        if rel(f).startswith(("installers/", "scripts/", "tools/"))
        for no, line in code_lines(f)
        if PIPE_TO_EARLY_EXIT.search(line)
    ]
    assert bad == [], "L-01: capture the output, then match with a here-string"


def test_no_vacuous_test_harness(files: list[Path]) -> None:
    bad = [
        f"{rel(f)}:{no}"
        for f in files
        if rel(f).startswith("tests/") and f.suffix in {".sh", ".bats", ""}
        for no, line in code_lines(f)
        if VACUOUS_HARNESS.search(line)
    ]
    assert bad == [], "L-02: run each case on its own and assert its status"


def test_scripts_are_executable(shell_scripts: list[Path]) -> None:
    bad = [rel(f) for f in shell_scripts if not f.stat().st_mode & 0o111]
    assert bad == []
