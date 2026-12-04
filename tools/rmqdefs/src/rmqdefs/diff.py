"""Two definitions documents -> what a rotation or change would add, remove or modify.

For review before an upload: `rmqdefs diff old.json new.json`. Hashes are never printed; a
changed hash shows as "password rotated".
"""

from typing import Any

from rmqdefs.validate import unwrap

Key = tuple[str, ...]


def _v(item: dict[str, Any]) -> str:
    return str(item.get("vhost", "/"))


def _index(doc: dict[str, Any]) -> dict[str, dict[Key, dict[str, Any]]]:
    def items(key: str) -> list[dict[str, Any]]:
        value = doc.get(key, [])
        return [v for v in value if isinstance(v, dict)] if isinstance(value, list) else []

    return {
        "user": {(str(u.get("name")),): u for u in items("users")},
        "vhost": {(str(v.get("name")),): v for v in items("vhosts")},
        "permission": {(str(p.get("user")), _v(p)): p for p in items("permissions")},
        "exchange": {(_v(e), str(e.get("name"))): e for e in items("exchanges")},
        "queue": {(_v(q), str(q.get("name"))): q for q in items("queues")},
        "binding": {
            (
                _v(b),
                str(b.get("source")),
                str(b.get("destination_type", "queue")),
                str(b.get("destination")),
                str(b.get("routing_key", "")),
            ): b
            for b in items("bindings")
        },
        "policy": {(_v(p), str(p.get("name"))): p for p in items("policies")},
    }


def _label(kind: str, key: Key) -> str:
    if kind == "binding":
        vh, src, dtype, dst, rk = key
        return f"binding {vh}/{src} -> {dtype} {dst} ({rk!r})"
    if kind == "permission":
        return f"permission {key[0]} on {key[1]}"
    return f"{kind} {'/'.join(key)}"


def _changes(kind: str, old: dict[str, Any], new: dict[str, Any]) -> str:
    if kind == "user":
        parts = []
        if old.get("password_hash") != new.get("password_hash"):
            parts.append("password rotated")
        if old.get("hashing_algorithm") != new.get("hashing_algorithm"):
            parts.append(f"hashing {old.get('hashing_algorithm')} -> {new.get('hashing_algorithm')}")
        if old.get("tags") != new.get("tags"):
            parts.append(f"tags {old.get('tags')!r} -> {new.get('tags')!r}")
        return ", ".join(parts)
    changed = sorted(k for k in set(old) | set(new) if old.get(k) != new.get(k))
    return ", ".join(f"{k} {old.get(k)!r} -> {new.get(k)!r}" for k in changed)


def diff(old_payload: Any, new_payload: Any) -> list[str]:
    """One line per difference: '+ ...' added, '- ...' removed, '~ ...: what' changed."""
    problems: list[Any] = []
    old_doc, new_doc = unwrap(old_payload, problems), unwrap(new_payload, problems)
    if old_doc is None or new_doc is None:
        raise ValueError("; ".join(str(p) for p in problems if p.level == "error"))
    old, new = _index(old_doc), _index(new_doc)
    lines: list[str] = []
    for kind in old:
        for key in sorted(old[kind].keys() - new[kind].keys()):
            lines.append(f"- {_label(kind, key)}")
        for key in sorted(new[kind].keys() - old[kind].keys()):
            lines.append(f"+ {_label(kind, key)}")
        for key in sorted(old[kind].keys() & new[kind].keys()):
            what = _changes(kind, old[kind][key], new[kind][key])
            if what:
                lines.append(f"~ {_label(kind, key)}: {what}")
    return lines
