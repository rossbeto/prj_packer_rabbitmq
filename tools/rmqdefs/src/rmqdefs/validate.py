"""Rules a definitions document must pass before it is uploaded (phase 005 plan, rules 1-7).

Each finding is one line. Errors fail `rmqdefs validate`; warnings are printed and do not (unless
--strict). The rules mirror what the first-boot bootstrap refuses, so a bad payload is caught on
the operator's machine instead of on a booting node.
"""

import re
from dataclasses import dataclass
from typing import Any

from rmqdefs.hashing import ALGORITHMS
from rmqdefs.render import ENV_PREFIX, OPTIONAL_KEY

# Keys `rabbitmqctl export_definitions` writes. A bare document must have one of the topology
# keys, as the bootstrap's payload_form requires.
TOPOLOGY_KEYS = ("users", "vhosts", "permissions", "exchanges", "queues", "bindings", "policies")
KNOWN_KEYS = {
    *TOPOLOGY_KEYS,
    "rabbit_version",
    "rabbitmq_version",
    "product_name",
    "product_version",
    "rabbitmq_definition_format",
    "original_cluster_name",
    "explanation",
    "topic_permissions",
    "parameters",
    "global_parameters",
    "operator_policies",
}
WIDE_OPEN = ".*"


@dataclass(frozen=True, order=True)
class Finding:
    level: str  # "error" | "warning"
    message: str

    def __str__(self) -> str:
        return f"{self.level}: {self.message}"


def _vhost(item: dict[str, Any]) -> str:
    return str(item.get("vhost", "/"))


def _tags(user: dict[str, Any]) -> list[str]:
    """Rule 7: real exports have both "a,b" (3.x) and ["a", "b"] (3.9+)."""
    tags = user.get("tags", [])
    if isinstance(tags, str):
        return [t.strip() for t in tags.split(",") if t.strip()]
    if isinstance(tags, list):
        return [str(t) for t in tags]
    return []


def _items(doc: dict[str, Any], key: str, out: list[Finding]) -> list[dict[str, Any]]:
    value = doc.get(key, [])
    if not isinstance(value, list) or not all(isinstance(v, dict) for v in value):
        out.append(Finding("error", f"{key} must be a list of objects"))
        return []
    return value


def _find_env(node: Any, where: str, out: list[Finding]) -> None:
    if isinstance(node, dict):
        for k, v in node.items():
            _find_env(v, f"{where}.{k}", out)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            _find_env(v, f"{where}[{i}]", out)
    elif isinstance(node, str) and node.startswith(ENV_PREFIX):
        out.append(
            Finding("error", f"{where}: unresolved {ENV_PREFIX} reference (render the template first)")
        )


def unwrap(payload: Any, out: list[Finding]) -> dict[str, Any] | None:
    """Rule 1: {"definitions": {...}} (wrapped) or the export itself (bare); nothing else."""
    if not isinstance(payload, dict):
        out.append(Finding("error", "the document is not a JSON object"))
        return None
    doc: dict[str, Any] = payload
    if "definitions" in payload:
        if set(payload) != {"definitions"} or not isinstance(payload["definitions"], dict):
            out.append(Finding("error", 'a wrapped document must be exactly {"definitions": {...}}'))
            return None
        doc = payload["definitions"]
    if not any(k in doc for k in TOPOLOGY_KEYS):
        out.append(Finding("error", "not a definitions document: none of " + ", ".join(TOPOLOGY_KEYS)))
        return None
    for key in sorted(set(doc) - KNOWN_KEYS):
        out.append(Finding("warning", f"unknown top-level key {key!r}"))
    return doc


def _check_users(users: list[dict[str, Any]], out: list[Finding]) -> None:
    for user in users:
        name = user.get("name")
        if not name:
            out.append(Finding("error", "a user without a name"))
            continue
        if name == "guest":
            out.append(Finding("error", "user guest: the default account must not be imported"))
        if OPTIONAL_KEY in user:
            out.append(Finding("error", f"user {name}: template-only key {OPTIONAL_KEY!r}"))
        if not user.get("password_hash"):
            out.append(Finding("error", f"user {name}: no password_hash"))
        algorithm = user.get("hashing_algorithm")
        if algorithm == "rabbit_password_hashing_md5":
            out.append(Finding("error", f"user {name}: md5 hashing is refused"))
        elif algorithm not in ALGORITHMS:
            out.append(
                Finding(
                    "error", f"user {name}: hashing_algorithm must be one of {', '.join(sorted(ALGORITHMS))}"
                )
            )


def _check_globals(doc: dict[str, Any], out: list[Finding]) -> None:
    for param in _items(doc, "global_parameters", out):
        if param.get("name") == "internal_cluster_id":
            out.append(
                Finding("error", "global parameter internal_cluster_id: belongs to the exporting cluster")
            )
        elif param.get("name") == "cluster_name":
            out.append(Finding("warning", "global parameter cluster_name: it renames every node's cluster"))


def _check_references(doc: dict[str, Any], allow_external: bool, out: list[Finding]) -> None:
    users_by_name = {u.get("name"): u for u in _items(doc, "users", [])}
    vhosts = {v.get("name") for v in _items(doc, "vhosts", out)}
    for perm in _items(doc, "permissions", out) + _items(doc, "topic_permissions", out):
        who, vh = perm.get("user"), _vhost(perm)
        if who not in users_by_name:
            out.append(Finding("error", f"permission for unknown user {who!r}"))
        if vh not in vhosts:
            out.append(Finding("error", f"permission for {who} on unknown vhost {vh!r}"))
    # Rule 5: full access everywhere is an administrator's, and must say so.
    for perm in _items(doc, "permissions", []):
        user = users_by_name.get(perm.get("user"))
        wide = all(perm.get(k) == WIDE_OPEN for k in ("configure", "write", "read"))
        if wide and user is not None and "administrator" not in _tags(user):
            message = f"user {perm.get('user')}: .* on configure/write/read without administrator"
            out.append(Finding("error", message))

    exchanges = {(_vhost(e), e.get("name")) for e in _items(doc, "exchanges", out)}
    queues = {(_vhost(q), q.get("name")) for q in _items(doc, "queues", out)}
    for kind, items in (("exchange", exchanges), ("queue", queues)):
        for vh, name in sorted(items, key=str):
            if vh not in vhosts:
                out.append(Finding("error", f"{kind} {vh}/{name}: unknown vhost"))
    if allow_external:
        return
    for b in _items(doc, "bindings", out):
        vh, src, dst = _vhost(b), b.get("source"), b.get("destination")
        dst_type = b.get("destination_type", "queue")
        # The default exchange "" exists in every vhost.
        if src != "" and (vh, src) not in exchanges:
            out.append(Finding("error", f"binding {vh}/{src} -> {dst}: unknown source exchange"))
        targets = queues if dst_type == "queue" else exchanges
        if (vh, dst) not in targets:
            out.append(Finding("error", f"binding {vh}/{src} -> {dst}: unknown destination {dst_type}"))


def _check_policies_and_queues(doc: dict[str, Any], out: list[Finding]) -> None:
    for pol in _items(doc, "policies", out) + _items(doc, "operator_policies", out):
        definition = pol.get("definition", {})
        keys = sorted(k for k in definition if k.startswith("ha-")) if isinstance(definition, dict) else []
        if keys:
            out.append(
                Finding(
                    "error", f"policy {pol.get('name')}: {', '.join(keys)} (classic mirroring is gone in 4.x)"
                )
            )
    for q in _items(doc, "queues", []):
        args = q.get("arguments") or {}
        qtype = args.get("x-queue-type", "classic") if isinstance(args, dict) else "classic"
        if qtype != "classic":
            continue
        bounded = any(k in args for k in ("x-message-ttl", "x-max-length", "x-max-length-bytes", "x-expires"))
        if not bounded and not _policy_bounds(doc, q):
            out.append(
                Finding("warning", f"queue {_vhost(q)}/{q.get('name')}: classic with no TTL or length limit")
            )


def _policy_bounds(doc: dict[str, Any], queue: dict[str, Any]) -> bool:
    for pol in _items(doc, "policies", []):
        definition = pol.get("definition", {})
        if not isinstance(definition, dict) or _vhost(pol) != _vhost(queue):
            continue
        if pol.get("apply-to", "all") not in ("all", "queues", "classic_queues"):
            continue
        limits = ("message-ttl", "max-length", "max-length-bytes", "expires")
        if any(k in definition for k in limits):
            try:
                if re.search(str(pol.get("pattern", "")), str(queue.get("name", ""))):
                    return True
            except re.error:
                continue
    return False


def validate(payload: Any, allow_external: bool = False) -> list[Finding]:
    """Every finding, errors first. An empty list means the document is good."""
    out: list[Finding] = []
    doc = unwrap(payload, out)
    if doc is not None:
        _find_env(doc, "$", out)
        _check_users(_items(doc, "users", out), out)
        _check_globals(doc, out)
        _check_references(doc, allow_external, out)
        _check_policies_and_queues(doc, out)
    # Errors first, the rest in the order found; duplicates (a key checked twice) once.
    unique = list(dict.fromkeys(out))
    return [f for f in unique if f.level == "error"] + [f for f in unique if f.level != "error"]
