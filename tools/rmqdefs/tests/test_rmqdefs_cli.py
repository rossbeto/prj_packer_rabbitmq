import io
import json
import shutil
import stat
import subprocess
from pathlib import Path
from typing import Any

import pytest
from conftest import DUMMY_ENV, TEMPLATE
from rmqdefs.cli import main
from rmqdefs.hashing import verify_password


@pytest.fixture
def env(monkeypatch: pytest.MonkeyPatch) -> None:
    for k, v in DUMMY_ENV.items():
        monkeypatch.setenv(k, v)
    monkeypatch.delenv("USERADMIN_PASSWORD", raising=False)


def write(path: Path, doc: Any) -> Path:
    path.write_text(json.dumps(doc))
    return path


class TestHash:
    def test_from_stdin(self, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> None:
        monkeypatch.setattr("sys.stdin", io.StringIO("s3cret\n"))
        assert main(["hash"]) == 0
        out = capsys.readouterr()
        assert verify_password("s3cret", out.out.strip())
        assert "s3cret" not in out.out + out.err

    def test_from_env_sha512(
        self, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
    ) -> None:
        monkeypatch.setenv("PW", "p")
        assert main(["hash", "--password-env", "PW", "--algorithm", "rabbit_password_hashing_sha512"]) == 0
        assert verify_password("p", capsys.readouterr().out.strip(), "rabbit_password_hashing_sha512")

    def test_empty_inputs(self, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> None:
        monkeypatch.setattr("sys.stdin", io.StringIO(""))
        assert main(["hash"]) == 2
        monkeypatch.delenv("PW", raising=False)
        assert main(["hash", "--password-env", "PW"]) == 2
        assert "PW is unset" in capsys.readouterr().err

    def test_no_password_argument_exists(self) -> None:
        with pytest.raises(SystemExit):
            main(["hash", "--password", "x"])


class TestRender:
    @pytest.mark.usefixtures("env")
    def test_writes_0600_and_logs_no_secret(self, tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
        out = tmp_path / "build" / "definitions.json"
        assert main(["render", str(TEMPLATE), "-o", str(out)]) == 0
        assert stat.S_IMODE(out.stat().st_mode) == 0o600
        logs = capsys.readouterr()
        assert "3 users" in logs.err
        doc = json.loads(out.read_text())
        for pw in DUMMY_ENV.values():
            assert pw not in logs.out + logs.err + out.read_text()
        assert main(["validate", str(out), "--strict"]) == 0
        assert {u["name"] for u in doc["users"]} == {"userA", "userB", "userC"}

    @pytest.mark.usefixtures("env")
    def test_a_missing_variable_writes_nothing(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
    ) -> None:
        monkeypatch.delenv("USERB_PASSWORD")
        out = tmp_path / "d.json"
        assert main(["render", str(TEMPLATE), "-o", str(out)]) == 2
        assert not out.exists()
        assert "USERB_PASSWORD is unset" in capsys.readouterr().err

    @pytest.mark.usefixtures("env")
    def test_an_invalid_result_writes_nothing(self, tmp_path: Path) -> None:
        tpl = json.loads(TEMPLATE.read_text())
        tpl["users"][0]["name"] = "guest"
        out = tmp_path / "d.json"
        assert main(["render", str(write(tmp_path / "t.json", tpl)), "-o", str(out)]) == 1
        assert not out.exists()


class TestValidate:
    def test_errors_exit_1_one_line_each(
        self, tmp_path: Path, rendered: dict[str, Any], capsys: pytest.CaptureFixture[str]
    ) -> None:
        rendered["users"][0]["hashing_algorithm"] = "rabbit_password_hashing_md5"
        rendered["users"][1]["name"] = "guest"
        assert main(["validate", str(write(tmp_path / "d.json", rendered))]) == 1
        lines = capsys.readouterr().err.splitlines()
        assert len([ln for ln in lines if ln.startswith("error: ")]) >= 2

    def test_strict_fails_on_warnings(self, tmp_path: Path, rendered: dict[str, Any]) -> None:
        rendered["surprise"] = 1
        f = write(tmp_path / "d.json", rendered)
        assert main(["validate", str(f)]) == 0
        assert main(["validate", str(f), "--strict"]) == 1

    def test_allow_external(self, tmp_path: Path, rendered: dict[str, Any]) -> None:
        rendered["bindings"][0]["source"] = "elsewhere"
        f = write(tmp_path / "d.json", rendered)
        assert main(["validate", str(f)]) == 1
        assert main(["validate", str(f), "--allow-external"]) == 0

    def test_unreadable_input_exits_2(self, tmp_path: Path) -> None:
        assert main(["validate", str(tmp_path / "missing.json")]) == 2


class TestDiff:
    def test_lines_and_exit_code(
        self, tmp_path: Path, rendered: dict[str, Any], capsys: pytest.CaptureFixture[str]
    ) -> None:
        old = write(tmp_path / "old.json", rendered)
        rendered["vhosts"].append({"name": "v2"})
        new = write(tmp_path / "new.json", rendered)
        assert main(["diff", str(old), str(new)]) == 0
        assert capsys.readouterr().out == "+ vhost v2\n"
        assert main(["diff", str(old), str(new), "--exit-code"]) == 1
        assert main(["diff", str(old), str(old), "--exit-code"]) == 0

    def test_not_a_document_exits_2(self, tmp_path: Path, rendered: dict[str, Any]) -> None:
        old = write(tmp_path / "old.json", rendered)
        assert main(["diff", str(old), str(write(tmp_path / "x.json", {"x": 1}))]) == 2


def test_console_script_is_installed() -> None:
    exe = shutil.which("rmqdefs")
    assert exe is not None
    r = subprocess.run([exe, "--help"], capture_output=True, text=True, check=True)
    assert "hash" in r.stdout
