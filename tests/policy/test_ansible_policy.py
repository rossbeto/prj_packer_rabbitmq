"""The Ansible layer: SSH Match rendering (D-12), pins, and the devsec contract we rely on."""

from __future__ import annotations

import json
import os
import re
import subprocess
from typing import Any

import pytest
import yaml

from tests.policy.conftest import ROOT

ANSIBLE = ROOT / "ansible"
COLLECTIONS = ANSIBLE / ".collections" / "ansible_collections"
RFC1918 = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]


def render(extra_vars: dict[str, Any] | None = None) -> Any:
    cmd = ["ansible-playbook", "-i", "localhost,", str(ROOT / "tests/ansible/render_ssh_match.yml")]
    if extra_vars is not None:
        cmd += ["--extra-vars", json.dumps(extra_vars)]
    env = {**os.environ, "ANSIBLE_CONFIG": str(ANSIBLE / "ansible.cfg"), "ANSIBLE_NOCOLOR": "1"}
    out = subprocess.run(cmd, capture_output=True, text=True, env=env, check=True).stdout
    match = re.search(r'"msg": "RENDERED=(.*)"\n', out)
    assert match, out
    return json.loads(match.group(1).encode().decode("unicode_escape"))


def test_default_allows_rfc1918_for_the_group_and_denies_everything_else() -> None:
    assert render() == [
        {"address": ",".join(RFC1918), "rules": ["AllowGroups ssh-users"]},
        {"address": "*," + ",".join(f"!{c}" for c in RFC1918), "rules": ["DenyUsers *"]},
    ]


def test_build_cidrs_are_added_to_both_blocks() -> None:
    rendered = render({"ssh_build_cidrs": ["203.0.113.7/32"]})
    assert rendered[0]["address"].endswith(",203.0.113.7/32")
    assert rendered[1]["address"].endswith(",!203.0.113.7/32")


def test_empty_allow_list_renders_no_match_blocks() -> None:
    """D-12 fallback 3: the role template skips Match blocks when the value is falsy."""
    assert render({"ssh_allowed_cidrs": []}) == []


def test_custom_allow_list_from_packer_json() -> None:
    """Packer passes one JSON --extra-vars document; lists must arrive as lists, not strings."""
    rendered = render({"ssh_allowed_cidrs": ["10.20.0.0/16"]})
    assert rendered[0]["address"] == "10.20.0.0/16"
    assert rendered[1]["address"] == "*,!10.20.0.0/16"


def test_every_collection_is_pinned_exactly() -> None:
    requirements = yaml.safe_load((ANSIBLE / "requirements.yml").read_text())
    for collection in requirements["collections"]:
        assert re.fullmatch(r"\d+\.\d+\.\d+", collection["version"]), collection


def test_ssh_hardening_runs_in_the_last_play() -> None:
    plays = yaml.safe_load((ANSIBLE / "playbook.yml").read_text())
    roles = [[r["role"] for r in play["roles"]] for play in plays]
    assert roles[-1] == ["devsec.hardening.ssh_hardening"]
    assert all("devsec.hardening.ssh_hardening" not in r for r in roles[:-1])


@pytest.mark.skipif(not COLLECTIONS.exists(), reason="run `make galaxy` first")
def test_devsec_template_consumes_address_and_rules() -> None:
    """Contract with devsec 10.4.0: the key names were read from its source, not from memory."""
    template = (COLLECTIONS / "devsec/hardening/roles/ssh_hardening/templates/opensshd.conf.j2").read_text()
    assert "{% if ssh_server_match_address %}" in template
    assert "Match Address {{ item.address }}" in template
    assert "{% for rule in item.rules %}" in template
    assert "{% for line in sshd_custom_options %}" in template


@pytest.mark.skipif(not COLLECTIONS.exists(), reason="run `make galaxy` first")
def test_overridden_devsec_variables_exist_upstream() -> None:
    """A typo in an override silently does nothing; every override must be a real role default."""
    roles = COLLECTIONS / "devsec/hardening/roles"
    for role, varfile in (("os_hardening", "os_hardening.yml"), ("ssh_hardening", "ssh_hardening.yml")):
        defaults = yaml.safe_load((roles / role / "defaults/main.yml").read_text())
        overrides = yaml.safe_load((ANSIBLE / "vars" / varfile).read_text())
        ours = {"ssh_match_cidrs"}  # helper variable, consumed in the same file
        unknown = set(overrides) - set(defaults) - ours
        assert not unknown, f"{varfile}: not variables of devsec {role}: {unknown}"


def test_installed_collections_match_the_pins() -> None:
    if not COLLECTIONS.exists():
        pytest.skip("run `make galaxy` first")
    requirements = yaml.safe_load((ANSIBLE / "requirements.yml").read_text())
    for collection in requirements["collections"]:
        info = COLLECTIONS / f"{collection['name']}-{collection['version']}.info"
        assert info.is_dir(), f"{collection['name']} {collection['version']} not installed: make galaxy"
