"""The bake order of build.pkr.hcl (phase 006): verify, then download the evidence, then gate,
and final-cleanup.sh is ALWAYS the last provisioner (L-12)."""

from __future__ import annotations

import re
from pathlib import Path

from tests.policy.conftest import ROOT

BUILD = ROOT / "images" / "rabbitmq-debian13" / "build.pkr.hcl"
MAIN = ROOT / "images" / "rabbitmq-debian13" / "main.pkr.hcl"
SCRIPTS = ROOT / "scripts"


def code(path: Path) -> str:
    """The file without comment lines, so a comment never satisfies (or breaks) a rule."""
    return "\n".join(ln for ln in path.read_text().splitlines() if not ln.lstrip().startswith(("#", "//")))


def position(text: str, pattern: str) -> int:
    matches = [m.start() for m in re.finditer(pattern, text)]
    assert len(matches) == 1, f"{pattern!r} must appear exactly once in build.pkr.hcl, found {len(matches)}"
    return matches[0]


def test_verification_order() -> None:
    text = code(BUILD)
    steps = [
        r"ERLANG_VERSION='\$\{var\.erlang_version\}' \./install",  # the RabbitMQ layer
        r"smoke-test\.sh\"",
        r"security-checks\.sh\"",
        r"audit\.sh collect",
        r'direction\s*=\s*"download"',
        r"audit\.sh gate",
        r"final-cleanup\.sh\"",
    ]
    positions = [position(text, p) for p in steps]
    assert positions == sorted(positions), list(zip(steps, positions, strict=True))


def test_final_cleanup_is_the_last_provisioner() -> None:
    text = code(BUILD)
    after = text[position(text, r"final-cleanup\.sh\"") :]
    assert not re.search(r"\bprovisioner\b", after), "a provisioner follows final-cleanup.sh"
    assert "post-processor" in after


def test_every_uploaded_script_exists_and_lib_goes_with_them() -> None:
    names = re.search(r"verify_scripts\s*=\s*\[([^\]]*)\]", code(MAIN))
    assert names is not None
    listed = re.findall(r'"([^"]+)"', names.group(1))
    assert "lib.sh" in listed
    for name in listed:
        assert (SCRIPTS / name).is_file(), name
    for script in ("smoke-test.sh", "security-checks.sh", "audit.sh", "final-cleanup.sh"):
        assert script in listed
        assert '. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"' in (SCRIPTS / script).read_text(), (
            f"{script} must source lib.sh"
        )


def test_every_downloaded_evidence_file_is_written_by_a_script() -> None:
    names = re.search(r"evidence_files\s*=\s*\[([^\]]*)\]", code(MAIN))
    assert names is not None
    written = "\n".join((SCRIPTS / s).read_text() for s in ("security-checks.sh", "audit.sh"))
    for name in re.findall(r'"([^"]+)"', names.group(1)):
        assert f'$EVIDENCE_DIR/{name}"' in written, f"no script writes {name}"


def test_cleanup_removes_every_per_build_identity() -> None:
    text = (SCRIPTS / "final-cleanup.sh").read_text()
    for needle in (
        '"$CLOUD_INIT" clean --logs --seed',
        '"$R/home/$SSH_USERNAME/.ssh" "$R/root/.ssh"',
        '"$R"/etc/ssh/ssh_host_*',
        '"$R/etc/machine-id"',
        '"$R"/var/lib/apt/lists/*',
        '"$JOURNALCTL" --vacuum-time=1s',
        ".bash_history",
    ):
        assert needle in text, needle
