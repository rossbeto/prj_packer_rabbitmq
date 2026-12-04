"""Documentation (phase 010): links resolve, and what the docs cite exists.

The security-controls matrix and the runbook cite tests, check functions and files by name.
A rename must fail CI here, not silently leave the docs pointing at nothing.
"""

from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path

import pytest

from tests.policy.conftest import ROOT, repo_files

DOCS = sorted(
    p
    for p in repo_files()
    if p.suffix == ".md" and ".collections" not in p.parts and "node_modules" not in p.parts
)
LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
TICKED = re.compile(r"`([^`\n]+)`")


def code_text(globs: list[str]) -> str:
    return "\n".join(p.read_text(errors="replace") for g in globs for p in ROOT.glob(g) if p.is_file())


@pytest.mark.parametrize("doc", DOCS, ids=lambda p: str(p.relative_to(ROOT)))
def test_relative_links_resolve(doc: Path) -> None:
    for target in LINK.findall(doc.read_text()):
        if re.match(r"^[a-z]+:", target) or target.startswith("#"):
            continue  # external or in-page
        path = (doc.parent / target.split("#", 1)[0]).resolve()
        assert path.exists(), f"{doc.relative_to(ROOT)}: broken link {target}"


CITING = [
    ROOT / "docs" / "security-controls.md",
    ROOT / "docs" / "first-real-build.md",
    ROOT / "docs" / "operations.md",
]


@pytest.mark.parametrize("doc", CITING, ids=lambda p: p.name)
def test_cited_tests_and_checks_exist(doc: Path) -> None:
    text = doc.read_text()
    tests = code_text(["tests/policy/*.py"])
    scripts = code_text(["scripts/*.sh", "installers/**/*.sh", "installers/*/install"])
    for name in set(TICKED.findall(text)):
        if re.fullmatch(r"test_[a-z0-9_]+", name):
            assert f"def {name}(" in tests, f"{doc.name}: no pytest {name}"
        elif re.fullmatch(r"(check|assert|strip|reset)_[a-z0-9_]+", name):
            assert f"{name}()" in scripts, f"{doc.name}: no shell function {name}"


@pytest.mark.parametrize("doc", CITING, ids=lambda p: p.name)
def test_cited_repo_paths_exist(doc: Path) -> None:
    """Backticked things that look like repository files must exist (first word only)."""
    roots = (
        "scripts/",
        "installers/",
        "infra/",
        "images/",
        "ansible/",
        "tests/",
        "tools/",
        "docs/",
        "definitions/",
        ".github/",
    )
    names = {p.name for p in repo_files()}
    for raw in set(TICKED.findall(doc.read_text())):
        word = raw.split()[0].split(":")[0].rstrip(",")
        if word.startswith(roots) and "<" not in word and "*" not in word:
            assert (ROOT / word).exists(), f"{doc.name}: {word} does not exist"
        elif re.fullmatch(r"[\w.-]+\.(sh|bats|py|hcl|tf|yml|conf|json)", word) and "<" not in word:
            assert word in names, f"{doc.name}: no file named {word}"


FENCE = re.compile(r"^```bash\n(.*?)^```", re.M | re.S)
SHELLCHECK = shutil.which("shellcheck")


@pytest.mark.skipif(SHELLCHECK is None, reason="shellcheck not installed (uv sync)")
@pytest.mark.parametrize(
    "doc", [d for d in DOCS if "```bash" in d.read_text()], ids=lambda p: str(p.relative_to(ROOT))
)
def test_bash_blocks_pass_shellcheck(doc: Path, tmp_path: Path) -> None:
    """The commands people copy from the docs. <placeholders> become a word so they parse."""
    assert SHELLCHECK
    for i, block in enumerate(FENCE.findall(doc.read_text())):
        script = tmp_path / f"block{i}.sh"
        body = re.sub(r"<[^<>\n]+>", "PLACEHOLDER", block)
        # SC2034 variables shown for the reader; SC2086 placeholders unquoted; SC2164 an interactive cd.
        script.write_text("#!/usr/bin/env bash\n" + body)
        res = subprocess.run(
            [SHELLCHECK, "-s", "bash", "-e", "SC2034,SC2086,SC1091,SC2164", str(script)],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res.returncode == 0, f"{doc.relative_to(ROOT)} bash block {i}:\n{body}\n{res.stdout}"
