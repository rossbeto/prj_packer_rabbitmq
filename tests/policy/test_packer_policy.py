"""Rules for the Packer template that `packer validate` cannot check.

validate proves the template is well-formed; these tests pin the decisions that keep the
image safe and reproducible (each names the decision or lesson it guards).
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

import hcl2
import pytest

from tests.policy.conftest import ROOT

IMAGE_DIR = ROOT / "images" / "rabbitmq-debian13"
VAR_REF = re.compile(r"\bvar\.([a-z0-9_]+)")


def unquote(value: Any) -> Any:
    """python-hcl2 keeps the quotes of string literals and block labels."""
    if isinstance(value, str) and len(value) >= 2 and value[0] == value[-1] == '"':
        return value[1:-1]
    return value


def load(path: Path) -> dict[str, Any]:
    """Top-level body of an HCL file, without python-hcl2's own __comments__-style keys."""
    with path.open() as handle:
        data: dict[str, Any] = hcl2.load(handle)
    return {key: value for key, value in data.items() if not key.startswith("__")}


def labelled(blocks: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    """[{'"name"': {...}}, ...] -> {"name": {...}}"""
    return {unquote(label): body for block in blocks for label, body in block.items()}


@pytest.fixture(scope="module")
def main() -> dict[str, Any]:
    return load(IMAGE_DIR / "main.pkr.hcl")


@pytest.fixture(scope="module")
def source(main: dict[str, Any]) -> dict[str, Any]:
    sources = labelled(main["source"])
    rabbitmq: dict[str, Any] = labelled([sources["amazon-ebs"]])["rabbitmq"]
    return rabbitmq


@pytest.fixture(scope="module")
def variables() -> dict[str, dict[str, Any]]:
    return labelled(load(IMAGE_DIR / "variables.pkr.hcl")["variable"])


def test_every_extra_launch_device_is_suppressed_in_the_ami(source: dict[str, Any]) -> None:
    """L-07: ami_block_device_mappings merges over the builder's; omitting a device keeps it."""
    launch = {m["device_name"] for m in source["launch_block_device_mappings"]}
    suppressed = {m["device_name"] for m in source["ami_block_device_mappings"] if m.get("no_device")}
    extra = launch - {"${var.root_device_name}"}
    assert extra, "expected the builder scratch data volume"
    assert extra <= suppressed, f"launch-only devices that would leak into the AMI: {extra - suppressed}"


def test_root_device_name_is_the_same_at_launch_and_in_the_ami(source: dict[str, Any]) -> None:
    ami_devices = {m["device_name"] for m in source["ami_block_device_mappings"] if not m.get("no_device")}
    assert ami_devices == {"${var.root_device_name}"}


def test_every_volume_is_encrypted(source: dict[str, Any]) -> None:
    assert all(m.get("encrypted") is True for m in source["launch_block_device_mappings"])
    assert source["encrypt_boot"] is True


def test_imdsv2_is_required_on_the_builder_and_the_ami(source: dict[str, Any]) -> None:
    (metadata,) = source["metadata_options"]
    assert unquote(metadata["http_tokens"]) == "required"
    assert unquote(source["imds_support"]) == "v2.0"


def test_ami_name_uses_regex_replace_not_literal_replace(main: dict[str, Any]) -> None:
    """L-04: replace() is literal in Packer, so '+' from a Debian version would reach the name."""
    text = (IMAGE_DIR / "main.pkr.hcl").read_text()
    assert "regex_replace(var.rabbitmq_version" in text
    assert not re.search(r"(?<!regex_)replace\(var\.rabbitmq_version", text)


def test_base_image_is_pinned_not_most_recent(main: dict[str, Any]) -> None:
    (data,) = labelled(main["data"])["amazon-ami"].values()
    assert "most_recent" not in data
    assert data["filters"]["image-id"] == "${var.base_ami_id}"
    assert data["owners"] == "${var.base_ami_owners}"


def test_amazon_plugin_is_pinned_exactly(main: dict[str, Any]) -> None:
    ((required,),) = (block["required_plugins"] for block in main["packer"])
    assert re.fullmatch(r"= \d+\.\d+\.\d+", unquote(required["amazon"]["version"]))


def test_base_ami_id_has_no_default(variables: dict[str, dict[str, Any]]) -> None:
    assert "default" not in variables["base_ami_id"]


def test_skip_create_ami_defaults_to_true(variables: dict[str, dict[str, Any]]) -> None:
    assert variables["skip_create_ami"]["default"] is True


def test_every_variable_has_a_description(variables: dict[str, dict[str, Any]]) -> None:
    undocumented = [name for name, body in variables.items() if not unquote(body.get("description", ""))]
    assert not undocumented


def test_variables_are_declared_and_used() -> None:
    declared = set(labelled(load(IMAGE_DIR / "variables.pkr.hcl")["variable"]))
    used: set[str] = set()
    for path in IMAGE_DIR.glob("*.pkr.hcl"):
        if path.name != "variables.pkr.hcl":
            used |= set(VAR_REF.findall(path.read_text()))
    assert used <= declared, f"undeclared: {used - declared}"
    assert declared <= used, f"declared but unused: {declared - used}"


@pytest.mark.parametrize("varfile", sorted(p.name for p in IMAGE_DIR.glob("*.pkrvars.hcl")))
def test_varfiles_set_only_declared_variables(varfile: str, variables: dict[str, dict[str, Any]]) -> None:
    assigned = set(load(IMAGE_DIR / varfile))
    assert assigned <= set(variables), f"{varfile}: unknown {assigned - set(variables)}"


def test_release_varfile_does_not_hardcode_a_commit() -> None:
    """The commit comes from `-var git_commit=$(git rev-parse HEAD)`, never from a file."""
    for varfile in IMAGE_DIR.glob("*.pkrvars.hcl"):
        assert "git_commit" not in load(varfile), varfile.name


@pytest.fixture(scope="module")
def build() -> dict[str, Any]:
    body: dict[str, Any] = load(IMAGE_DIR / "build.pkr.hcl")["build"][0]
    return body


def provisioners(build: dict[str, Any], kind: str) -> list[dict[str, Any]]:
    return [body for block in build["provisioner"] for label, body in block.items() if unquote(label) == kind]


def test_ansible_plugin_is_pinned_exactly(main: dict[str, Any]) -> None:
    ((required,),) = (block["required_plugins"] for block in main["packer"])
    assert re.fullmatch(r"= \d+\.\d+\.\d+", unquote(required["ansible"]["version"]))


def test_ansible_reaches_the_builder_through_packers_connection(build: dict[str, Any]) -> None:
    """D-12: the Match rules deny new connections from the builder's address; the proxy reuses one."""
    (ansible,) = provisioners(build, "ansible")
    assert ansible["use_proxy"] is True
    assert "jsonencode(local.ansible_vars)" in str(ansible["extra_arguments"])


def test_every_pre_ansible_installer_exists_and_is_executable(main: dict[str, Any]) -> None:
    (local_block,) = (b for b in main["locals"] if "pre_ansible_installers" in b)
    for name in local_block["pre_ansible_installers"]:
        install = ROOT / "installers" / unquote(name) / "install"
        assert install.is_file(), install
        assert install.stat().st_mode & 0o111, f"{install} is not executable"


def test_installers_run_apt_baseline_first(main: dict[str, Any]) -> None:
    """dynamic blocks iterate a map in LEXICAL key order, not source order: apt-baseline (gnupg,
    python3-apt) must sort first. Renaming an installer can silently reorder the bake."""
    (local_block,) = (b for b in main["locals"] if "pre_ansible_installers" in b)
    assert min(unquote(k) for k in local_block["pre_ansible_installers"]) == "apt-baseline"
