"""The policy patterns must catch what they claim to (a negative twin for every rule)."""

from __future__ import annotations

import pytest

from tests.policy.test_repo_policy import PIPE_TO_EARLY_EXIT, PRIVATE_KEY_NAMES, STRICT_MODE, VACUOUS_HARNESS


@pytest.mark.parametrize(
    "line",
    [
        "rabbitmq-plugins list -e | grep -q rabbitmq_management",
        "x | grep -Eq foo",
        "y |head -1",
        "z | grep --quiet a",
    ],
)
def test_pipe_pattern_catches(line: str) -> None:
    assert PIPE_TO_EARLY_EXIT.search(line)


@pytest.mark.parametrize("line", ['grep -q foo <<<"$X"', "X=$(cmd)", "cmd | grep foo", "a | heading"])
def test_pipe_pattern_allows(line: str) -> None:
    assert not PIPE_TO_EARLY_EXIT.search(line)


def test_vacuous_pattern() -> None:
    assert VACUOUS_HARNESS.search("( set -e; false ) && echo ok || echo fail")
    assert not VACUOUS_HARNESS.search('run bash -c "false"')


def test_strict_mode_pattern() -> None:
    assert STRICT_MODE.search("#!/bin/bash\nset -euo pipefail\n")
    assert STRICT_MODE.search("set -euxo pipefail")
    assert not STRICT_MODE.search("set -e")


@pytest.mark.parametrize("name", ["id_rsa", "id_ed25519.pub", "server.pem", "tls.key"])
def test_key_names_caught(name: str) -> None:
    assert PRIVATE_KEY_NAMES.search(name)


@pytest.mark.parametrize("name", ["keys.md", "id_mapping.sh", "versions.env"])
def test_key_names_allowed(name: str) -> None:
    assert not PRIVATE_KEY_NAMES.search(name)
