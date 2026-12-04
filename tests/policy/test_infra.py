"""Terraform under infra/ (phases 008-009): the rules a mocked `terraform test` cannot see, and
the CONTRACT between the node module and the AMI (the same names on both sides).

Read on the text with comments stripped, so that a comment explaining a rule cannot break it.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from tests.policy.conftest import ROOT

INFRA = ROOT / "infra"
MODULES = sorted(p.parent for p in INFRA.glob("*/versions.tf"))
NODE = INFRA / "rabbitmq-node"
FILES = ROOT / "installers" / "rabbitmq" / "files"


def hcl(path: Path) -> str:
    """HCL without # and // comments (good enough here: no '#' inside our strings)."""
    return "\n".join(re.sub(r"\s*(#|//).*$", "", line) for line in path.read_text().splitlines())


def module_text(module: Path) -> str:
    return "\n".join(hcl(p) for p in sorted(module.glob("*.tf")))


def shell_default(path: Path, key: str) -> str:
    m = re.search(rf"^{key}=(\S+)$", path.read_text(), re.M)
    assert m, f"{key} not in {path.name}"
    return m.group(1)


def test_modules_found() -> None:
    assert {m.name for m in MODULES} == {"github-oidc", "rabbitmq-node"}


@pytest.mark.parametrize("module", MODULES, ids=lambda p: p.name)
def test_module_is_tested_locked_and_in_make(module: Path) -> None:
    assert list((module / "tests").glob("*.tftest.hcl")), "a terraform test file"
    assert "mock_provider" in (next((module / "tests").glob("*.tftest.hcl"))).read_text()
    assert (module / ".terraform.lock.hcl").is_file(), "the lock file is committed"
    tf_modules = re.search(r"^TF_MODULES := (.+)$", (ROOT / "Makefile").read_text(), re.M)
    assert tf_modules
    assert f"infra/{module.name}" in tf_modules.group(1).split()


@pytest.mark.parametrize("module", MODULES, ids=lambda p: p.name)
def test_no_secret_value_in_state(module: Path) -> None:
    """A secret VALUE in Terraform ends up in plain text in the state."""
    text = module_text(module)
    assert 'resource "aws_secretsmanager_secret_version"' not in text
    assert "secret_string" not in text


@pytest.mark.parametrize("module", MODULES, ids=lambda p: p.name)
def test_no_credentials_in_code(module: Path) -> None:
    text = module_text(module)
    keys = ("access_key", "secret_key", "profile", "assume_role")
    for pattern in (rf"^\s*{k}\s*(=|\{{)" for k in keys):
        assert not re.search(pattern, text, re.M), f"{module.name}: {pattern}"


def test_node_has_no_key_pair_and_no_public_ip() -> None:
    text = module_text(NODE)
    assert not re.search(r"^\s*key_name\s*=", text, re.M)
    assert re.search(r"^\s*associate_public_ip_address\s*=\s*false", text, re.M)


def test_node_has_no_ssh_or_management_ingress() -> None:
    text = module_text(NODE)
    ports = {int(p) for p in re.findall(r"from_port\s*=\s*(\d+)", text)}
    assert ports <= {5672, 443}, ports
    assert "15672" not in re.sub(r'"aws ssm start-session[^"]*"', "", text)


# ── The contract with the AMI ───────────────────────────────────────────────────────────────
def test_data_device_matches_the_ami() -> None:
    device = shell_default(FILES / "rmq-data-volume.default", "RMQ_DATA_DEVICE")
    assert re.search(rf'device_name\s*=\s*"{re.escape(device)}"', module_text(NODE))


def test_secret_tag_matches_the_ami() -> None:
    tag = shell_default(FILES / "rmq-ami.default", "RMQ_SECRET_TAG")
    assert re.search(rf'secret_tag\s*=\s*"{tag}"', module_text(NODE))


def test_ssm_document_runs_the_installed_bootstrap_from_the_secret() -> None:
    install = (ROOT / "installers" / "rabbitmq" / "install").read_text()
    m = re.search(r"^put 0755 rmq-definitions-bootstrap\.sh (\S+)$", install, re.M)
    assert m
    assert f"{m.group(1)} --force --source=secret" in module_text(NODE)


def test_data_volume_minimum_leaves_room_above_the_disk_alarm() -> None:
    """U-V33: a disk alarm blocks every publisher; the minimum must be well above the limit."""
    conf = (FILES / "rabbitmq.conf").read_text()
    m = re.search(r"^disk_free_limit\.absolute\s*=\s*(\d+)GB$", conf, re.M)
    assert m
    limit_gb = int(m.group(1))
    v = re.search(r"var\.data_volume_size\s*>=\s*(\d+)", module_text(NODE))
    assert v
    assert int(v.group(1)) >= 5 * limit_gb


def test_node_ami_lookup_matches_the_bake_tags() -> None:
    bake = (ROOT / "images" / "rabbitmq-debian13" / "variables.pkr.hcl").read_text()
    project = re.search(r'variable "project".*?default\s*=\s*"([^"]+)"', bake, re.S)
    image = re.search(r'variable "image_name".*?default\s*=\s*"([^"]+)"', bake, re.S)
    assert project
    assert image
    text = (NODE / "variables.tf").read_text()
    assert re.search(rf'variable "project".*?default\s*=\s*"{project.group(1)}"', text, re.S)
    assert re.search(rf'variable "ami_name_prefix".*?default\s*=\s*"{image.group(1)}-"', text, re.S)
