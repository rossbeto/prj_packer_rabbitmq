"""Template + environment -> definitions document.

Template conventions (template-only; none of them survives rendering):
  "password_hash": "@env:VAR"   VAR holds the PLAINTEXT password; it is hashed here, with the
                                user's hashing_algorithm (default sha256). The plaintext never
                                reaches the output, a log line or an exception message.
  any other "@env:VAR" string   replaced by VAR's value as it is (non-secret settings).
  "_optional": true on a user   if its password variable is unset, the user and its permissions
                                are dropped (e.g. an administrator account only some setups want).
Any variable that is unset or empty is an error (fail closed), except for an optional user.
"""

import json
import os
from collections.abc import Mapping
from pathlib import Path
from typing import Any

from rmqdefs import DefinitionsError
from rmqdefs.hashing import DEFAULT_ALGORITHM, hash_password

ENV_PREFIX = "@env:"
OPTIONAL_KEY = "_optional"


def _env_name(value: Any) -> str | None:
    if isinstance(value, str) and value.startswith(ENV_PREFIX):
        name = value[len(ENV_PREFIX) :]
        if not name:
            raise DefinitionsError("an empty @env: reference")
        return name
    return None


def _lookup(env: Mapping[str, str], name: str, where: str) -> str:
    value = env.get(name, "")
    if value == "":
        raise DefinitionsError(f"{where}: environment variable {name} is unset or empty")
    return value


def _substitute(node: Any, env: Mapping[str, str], where: str) -> Any:
    if isinstance(node, dict):
        return {k: _substitute(v, env, f"{where}.{k}") for k, v in node.items()}
    if isinstance(node, list):
        return [_substitute(v, env, f"{where}[{i}]") for i, v in enumerate(node)]
    name = _env_name(node)
    return node if name is None else _lookup(env, name, where)


def _render_users(users: list[Any], env: Mapping[str, str]) -> tuple[list[Any], set[str]]:
    rendered: list[Any] = []
    dropped: set[str] = set()
    for i, user in enumerate(users):
        if not isinstance(user, dict):
            raise DefinitionsError(f"users[{i}] is not an object")
        user = dict(user)
        label = f"user {user.get('name', i)!s}"
        optional = user.pop(OPTIONAL_KEY, False) is True
        var = _env_name(user.get("password_hash"))
        if var is not None:
            if optional and env.get(var, "") == "":
                dropped.add(str(user.get("name")))
                continue
            algorithm = user.setdefault("hashing_algorithm", DEFAULT_ALGORITHM)
            try:
                user["password_hash"] = hash_password(_lookup(env, var, label), algorithm)
            except ValueError as exc:
                raise DefinitionsError(f"{label}: {exc}") from None
        rendered.append(_substitute(user, env, label))
    return rendered, dropped


def render(template: Any, env: Mapping[str, str] | None = None) -> dict[str, Any]:
    """The rendered document. Raises DefinitionsError (no secret in the message) on any problem."""
    env = os.environ if env is None else env
    if not isinstance(template, dict):
        raise DefinitionsError("the template is not a JSON object")
    doc = dict(template)
    dropped: set[str] = set()
    if "users" in doc:
        if not isinstance(doc["users"], list):
            raise DefinitionsError("users is not a list")
        doc["users"], dropped = _render_users(doc["users"], env)
    for key in ("permissions", "topic_permissions"):
        if isinstance(doc.get(key), list):
            doc[key] = [p for p in doc[key] if not (isinstance(p, dict) and p.get("user") in dropped)]
    for key in doc:
        if key != "users":  # assignment to an existing key keeps the template's key order
            doc[key] = _substitute(doc[key], env, key)
    return doc


def write_private(path: Path, doc: Any) -> None:
    """Write `doc` as JSON with mode 0600, also when the file already exists with wider bits."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.fchmod(fd, 0o600)
        os.write(fd, (json.dumps(doc, indent=2) + "\n").encode("utf-8"))
    finally:
        os.close(fd)


def load_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except OSError as exc:
        raise DefinitionsError(f"{path}: {exc.strerror}") from None
    except json.JSONDecodeError as exc:
        raise DefinitionsError(f"{path}: not valid JSON (line {exc.lineno})") from None
