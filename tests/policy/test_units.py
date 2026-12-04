"""systemd units and drop-ins of the RabbitMQ layer (D-21, D-31, D-44).

The rules are checked on parsed DIRECTIVES, never on raw text: the unit files explain in
comments why After=cloud-final.service is forbidden, and a text grep once passed or failed on
the comment instead of the directive.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from tests.policy.conftest import ROOT

FILES = ROOT / "installers" / "rabbitmq" / "files"
UNIT_FILES = sorted(FILES.glob("*.service")) + sorted(FILES.glob("rabbitmq-server-*.conf"))
CLOUD_INIT = re.compile(r"cloud-(init|config|final)")

Directives = dict[str, dict[str, list[str]]]


def parse(path: Path) -> Directives:
    """section -> key -> values (systemd allows repeated keys; comments and blanks skipped)."""
    sections: Directives = {}
    current = ""
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith(("#", ";")):
            continue
        if line.startswith("[") and line.endswith("]"):
            current = line[1:-1]
            sections.setdefault(current, {})
            continue
        key, _, value = line.partition("=")
        sections.setdefault(current, {}).setdefault(key.strip(), []).append(value.strip())
    return sections


def values(unit: Directives, section: str, key: str) -> list[str]:
    return [v for value in unit.get(section, {}).get(key, []) for v in value.split()]


def seconds(value: str) -> int:
    match = re.fullmatch(r"(\d+)(s|min)?", value)
    assert match, f"unsupported time span {value!r}"
    return int(match.group(1)) * (60 if match.group(2) == "min" else 1)


@pytest.mark.parametrize("path", UNIT_FILES, ids=lambda p: p.name)
def test_no_ordering_or_waiting_on_cloud_init(path: Path) -> None:
    """D-44 / L-25, L-26: an ordering cycle (job deleted) or a deadlock of multi-user.target."""
    unit = parse(path)
    for key in ("After", "Before", "Wants", "Requires", "BindsTo", "Requisite"):
        assert not [v for v in values(unit, "Unit", key) if CLOUD_INIT.search(v)], f"{path.name}: {key}="
    for key in ("ExecStartPre", "ExecStart", "ExecStartPost"):
        assert not [v for v in unit.get("Service", {}).get(key, []) if "cloud-init status" in v]


@pytest.mark.parametrize("path", sorted(FILES.glob("*.service")), ids=lambda p: p.name)
def test_oneshots_are_bounded(path: Path) -> None:
    unit = parse(path)
    if values(unit, "Service", "Type") == ["oneshot"]:
        (timeout,) = values(unit, "Service", "TimeoutStartSec")
        assert 0 < seconds(timeout) <= 300


def test_bootstrap_unit_directives() -> None:
    unit = parse(FILES / "rmq-definitions-bootstrap.service")
    assert values(unit, "Unit", "After") == ["rabbitmq-server.service", "network-online.target"]
    assert values(unit, "Unit", "Requires") == ["rabbitmq-server.service"]
    assert values(unit, "Unit", "ConditionPathExists") == ["!/var/lib/rabbitmq/.rmq-bootstrap-done"]
    assert values(unit, "Service", "Type") == ["oneshot"]
    assert values(unit, "Service", "RemainAfterExit") == ["yes"]


def test_the_marker_path_matches_the_script() -> None:
    script = (FILES / "rmq-definitions-bootstrap.sh").read_text()
    assert "DONE_MARKER=$STATE_DIR/.rmq-bootstrap-done" in script
    assert "RMQ_STATE_DIR:-/var/lib/rabbitmq" in script


def test_data_volume_runs_before_the_broker_and_the_broker_requires_it() -> None:
    volume = parse(FILES / "rmq-data-volume.service")
    assert values(volume, "Unit", "DefaultDependencies") == ["no"]
    assert "rabbitmq-server.service" in values(volume, "Unit", "Before")
    dropin = parse(FILES / "rabbitmq-server-datavol.conf")
    assert values(dropin, "Unit", "After") == ["rmq-data-volume.service"]
    assert values(dropin, "Unit", "Requires") == ["rmq-data-volume.service"]


def test_broker_sandbox_drop_in() -> None:
    """D-21: PrivateTmp is load-bearing for the bootstrap's staging path (L-28)."""
    service = parse(FILES / "rabbitmq-server-hardening.conf")["Service"]
    for key in ("NoNewPrivileges", "ProtectHome", "PrivateTmp", "PrivateDevices", "RestrictSUIDSGID"):
        assert service[key] == ["yes"], key
    assert service["ProtectSystem"] == ["full"]
    assert service["LimitNOFILE"] == ["1048576"]


def test_management_listens_on_loopback_only() -> None:
    conf = dict(
        line.split(" = ", 1)
        for line in (FILES / "rabbitmq.conf").read_text().splitlines()
        if " = " in line and not line.startswith("#")
    )
    assert conf["management.tcp.ip"] == "127.0.0.1"
    assert conf["loopback_users.guest"] == "true"
    assert conf["disk_free_limit.absolute"] == "2GB"


def test_no_check_reaches_the_loopback_listener_by_hostname() -> None:
    """With management on 127.0.0.1, `rabbitmq-diagnostics check_port_connectivity` (it dials
    every listener through the node's hostname) always fails: found in L2, phase 007."""
    scripts = sorted((ROOT / "scripts").glob("*.sh")) + sorted((ROOT / "tests" / "container").rglob("*.sh"))
    for script in scripts:
        code = "\n".join(ln for ln in script.read_text().splitlines() if not ln.lstrip().startswith("#"))
        assert "check_port_connectivity" not in code, script


def test_bootstrap_has_no_user_data_or_plaintext_path() -> None:
    """D-41/D-42: user-data is not a secret store; plaintext passwords are not a payload form."""
    script = (FILES / "rmq-definitions-bootstrap.sh").read_text()
    code = "\n".join(line for line in script.splitlines() if not line.lstrip().startswith("#"))
    assert not re.search(r"""imds\s+["']?user-data|latest/user-data""", code), "user-data fetched as a source"
    assert "add_user" not in code
    assert "change_password" not in code


def test_every_installed_file_exists() -> None:
    install = (ROOT / "installers" / "rabbitmq" / "install").read_text()
    for name in re.findall(r"^put \d{4} (\S+) ", install, flags=re.MULTILINE):
        assert (FILES / name).is_file(), name
    shipped = {p.name for p in FILES.iterdir()}
    installed = set(re.findall(r"^put \d{4} (\S+) ", install, flags=re.MULTILINE))
    assert shipped == installed, f"shipped but not installed: {shipped - installed}"
