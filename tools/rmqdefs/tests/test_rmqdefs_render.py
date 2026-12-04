import copy
import json
import stat
from pathlib import Path
from typing import Any

import pytest
from conftest import DUMMY_ENV
from hypothesis import given
from hypothesis import strategies as st
from rmqdefs import DefinitionsError
from rmqdefs.hashing import verify_password
from rmqdefs.render import load_json, render, write_private


def test_the_committed_template_holds_no_hash_or_password(template: dict[str, Any]) -> None:
    for user in template["users"]:
        assert user["password_hash"] == f"@env:{user['name'].upper()}_PASSWORD"


def test_hashes_each_password_and_keeps_no_plaintext(template: dict[str, Any]) -> None:
    doc = render(template, DUMMY_ENV)
    users = {u["name"]: u for u in doc["users"]}
    assert set(users) == {"userA", "userB", "userC"}
    assert verify_password("pw-A-dummy", users["userA"]["password_hash"])
    text = json.dumps(doc)
    for pw in DUMMY_ENV.values():
        assert pw not in text
    assert "@env:" not in text
    assert "_optional" not in text


def test_optional_user_dropped_with_its_permissions(template: dict[str, Any]) -> None:
    doc = render(template, DUMMY_ENV)
    assert "userAdmin" not in {p["user"] for p in doc["permissions"]}


def test_optional_user_kept_when_its_variable_is_set(template: dict[str, Any]) -> None:
    doc = render(template, {**DUMMY_ENV, "USERADMIN_PASSWORD": "adm"})
    admin = next(u for u in doc["users"] if u["name"] == "userAdmin")
    assert verify_password("adm", admin["password_hash"])
    assert "userAdmin" in {p["user"] for p in doc["permissions"]}


def test_key_order_is_the_templates(template: dict[str, Any]) -> None:
    assert list(render(copy.deepcopy(template), DUMMY_ENV)) == list(template)


@pytest.mark.parametrize("missing", ["USERA_PASSWORD", "USERC_PASSWORD"])
def test_a_missing_required_variable_fails_without_leaking(
    template: dict[str, Any], missing: str, capsys: pytest.CaptureFixture[str]
) -> None:
    env = {k: v for k, v in DUMMY_ENV.items() if k != missing}
    with pytest.raises(DefinitionsError, match=missing) as exc:
        render(template, env)
    for pw in env.values():
        assert pw not in str(exc.value)
    out = capsys.readouterr()
    assert out.out == out.err == ""


def test_empty_counts_as_unset(template: dict[str, Any]) -> None:
    with pytest.raises(DefinitionsError, match="unset or empty"):
        render(template, {**DUMMY_ENV, "USERB_PASSWORD": ""})


def test_generic_substitution_and_default_algorithm() -> None:
    tpl = {"users": [{"name": "u", "password_hash": "@env:P"}], "vhosts": [{"name": "@env:VH"}]}
    doc = render(tpl, {"P": "p", "VH": "prod"})
    assert doc["vhosts"] == [{"name": "prod"}]
    assert doc["users"][0]["hashing_algorithm"] == "rabbit_password_hashing_sha256"


@pytest.mark.parametrize(
    ("tpl", "msg"),
    [
        ([], "not a JSON object"),
        ({"users": {}}, "users is not a list"),
        ({"users": ["x"]}, r"users\[0\] is not an object"),
        ({"vhosts": [{"name": "@env:"}]}, "empty @env"),
        (
            {
                "users": [
                    {
                        "name": "u",
                        "password_hash": "@env:P",
                        "hashing_algorithm": "rabbit_password_hashing_md5",
                    }
                ]
            },
            "unsupported",
        ),
    ],
)
def test_bad_templates(tpl: Any, msg: str) -> None:
    with pytest.raises(DefinitionsError, match=msg):
        render(tpl, {"P": "p"})


def test_uses_the_process_environment_by_default(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("RMQDEFS_TEST_VH", "from-env")
    assert render({"vhosts": [{"name": "@env:RMQDEFS_TEST_VH"}]})["vhosts"][0]["name"] == "from-env"


@given(password=st.text(min_size=1).filter(lambda s: "\x00" not in s))
def test_any_password_renders_and_verifies(password: str) -> None:
    doc = render({"users": [{"name": "u", "password_hash": "@env:P"}]}, {"P": password})
    assert verify_password(password, doc["users"][0]["password_hash"])


def test_write_private_is_0600_even_over_a_wider_file(tmp_path: Path) -> None:
    out = tmp_path / "sub" / "definitions.json"
    out.parent.mkdir()
    out.write_text("old")
    out.chmod(0o644)
    write_private(out, {"a": 1})
    assert stat.S_IMODE(out.stat().st_mode) == 0o600
    assert json.loads(out.read_text()) == {"a": 1}


def test_load_json_errors(tmp_path: Path) -> None:
    with pytest.raises(DefinitionsError, match="No such file"):
        load_json(tmp_path / "nope.json")
    bad = tmp_path / "bad.json"
    bad.write_text("{\n,")
    with pytest.raises(DefinitionsError, match="not valid JSON"):
        load_json(bad)
