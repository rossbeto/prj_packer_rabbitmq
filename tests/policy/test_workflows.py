"""GitHub Actions workflows (phase 008): what may start a bake, and who holds credentials.

actionlint and zizmor (make lint-actions) check the workflows in general; these are the
project's own rules, on the PARSED YAML so that a comment cannot pass or fail them.
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

import pytest
import yaml

from tests.policy.conftest import ROOT

WORKFLOWS = ROOT / ".github" / "workflows"
BUILD = WORKFLOWS / "build-ami.yml"
VALIDATE = WORKFLOWS / "validate.yml"
ALL = sorted(WORKFLOWS.glob("*.yml")) + sorted(WORKFLOWS.glob("*.yaml"))
# owner/repo[/path]@<40 hex> # v<version>
PINNED = re.compile(r"^[\w.-]+/[\w./-]+@[0-9a-f]{40}$")
USES_LINE = re.compile(r"^\s*(?:-\s+)?uses:\s*(\S+)\s*(#.*)?$")


def load(path: Path) -> dict[str, Any]:
    doc = yaml.safe_load(path.read_text())
    assert isinstance(doc, dict), path
    # YAML 1.1: a bare `on:` key parses as the boolean True.
    if True in doc:
        doc["on"] = doc.pop(True)
    return doc


def steps(doc: dict[str, Any]) -> list[dict[str, Any]]:
    return [s for job in doc["jobs"].values() for s in job.get("steps", [])]


def test_both_workflows_exist() -> None:
    assert BUILD.is_file()
    assert VALIDATE.is_file()


def test_build_is_dispatch_only() -> None:
    triggers = load(BUILD)["on"]
    assert isinstance(triggers, dict)
    assert set(triggers) == {"workflow_dispatch"}, (
        "build-ami.yml must have no trigger but workflow_dispatch (no push, schedule, PR)"
    )


def test_build_defaults_to_no_ami() -> None:
    inputs = load(BUILD)["on"]["workflow_dispatch"]["inputs"]
    assert inputs["skip-create"]["default"] is True
    assert inputs["mode"]["default"] == "test"


@pytest.mark.parametrize("path", ALL, ids=lambda p: p.name)
def test_top_level_permissions_are_read_only(path: Path) -> None:
    assert load(path).get("permissions") == {"contents": "read"}, path.name


def test_only_the_build_job_gets_a_token() -> None:
    for path in ALL:
        doc = load(path)
        assert "id-token" not in (doc.get("permissions") or {}), f"{path.name}: id-token at top level"
        for name, job in doc["jobs"].items():
            perms = job.get("permissions") or {}
            if path == BUILD and name == "bake":
                assert perms == {"contents": "read", "id-token": "write"}
            else:
                assert "id-token" not in perms, f"{path.name}:{name} must not get an OIDC token"


def test_build_job_runs_in_the_trusted_environment() -> None:
    """The role trusts exactly ...:environment:ami-build (infra/github-oidc)."""
    job = load(BUILD)["jobs"]["bake"]
    assert job.get("environment") == "ami-build"
    tf = (ROOT / "infra" / "github-oidc" / "variables.tf").read_text()
    assert re.search(r'variable "github_environment".*?default\s*=\s*"ami-build"', tf, re.S)


def test_bakes_are_never_cancelled() -> None:
    assert load(BUILD)["concurrency"]["cancel-in-progress"] is False


def test_validate_holds_no_aws_credentials() -> None:
    for s in steps(load(VALIDATE)):
        assert "configure-aws-credentials" not in s.get("uses", "")
    text = VALIDATE.read_text()
    assert "secrets." not in text
    assert "vars.AWS" not in text


@pytest.mark.parametrize("path", ALL, ids=lambda p: p.name)
def test_every_action_is_pinned_by_sha_with_a_version_comment(path: Path) -> None:
    lines = [m for line in path.read_text().splitlines() if (m := USES_LINE.match(line))]
    assert lines, f"{path.name}: no uses: lines"
    for m in lines:
        ref, comment = m.group(1), m.group(2) or ""
        assert PINNED.match(ref), f"{path.name}: {ref} is not pinned to a commit SHA"
        assert re.match(r"#\s*v\d", comment), f"{path.name}: {ref} has no '# vX.Y.Z' comment"


@pytest.mark.parametrize("path", ALL, ids=lambda p: p.name)
def test_checkout_keeps_no_credentials(path: Path) -> None:
    for s in steps(load(path)):
        if s.get("uses", "").startswith("actions/checkout@"):
            assert s.get("with", {}).get("persist-credentials") is False, path.name


@pytest.mark.parametrize("path", ALL, ids=lambda p: p.name)
def test_no_expression_inside_run(path: Path) -> None:
    """Inputs reach scripts through env:, never ${{ }} in run: (template injection)."""
    for s in steps(load(path)):
        assert "${{" not in s.get("run", ""), f"{path.name}: step {s.get('name')!r}"


def test_validate_runs_exactly_make_ci() -> None:
    runs = [s.get("run", "").strip() for s in steps(load(VALIDATE))]
    assert "make ci" in runs
