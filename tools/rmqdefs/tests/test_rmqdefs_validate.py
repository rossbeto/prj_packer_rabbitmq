"""Every rule: one failing fixture (a mutation of the rendered template), plus the valid one."""

import copy
from collections.abc import Callable
from typing import Any

import pytest
from rmqdefs.validate import Finding, validate

Doc = dict[str, Any]


def errors(doc: Any, **kw: bool) -> list[str]:
    return [f.message for f in validate(doc, **kw) if f.level == "error"]


def warnings(doc: Any) -> list[str]:
    return [f.message for f in validate(doc) if f.level == "warning"]


def test_the_rendered_template_is_clean(rendered: Doc) -> None:
    assert validate(rendered) == []


def test_wrapped_form_is_accepted(rendered: Doc) -> None:
    assert validate({"definitions": rendered}) == []


def test_finding_str() -> None:
    assert str(Finding("error", "x")) == "error: x"


def _set(path: str, value: Any) -> Callable[[Doc], None]:
    def mutate(doc: Doc) -> None:
        key, idx, field = path.split(".")
        doc[key][int(idx)][field] = value

    return mutate


def _append(key: str, item: Any) -> Callable[[Doc], None]:
    return lambda doc: doc.setdefault(key, []).append(item)


ALL_OPEN = {"configure": ".*", "write": ".*", "read": ".*"}

# (rule, mutation, expected error substring)
CASES: list[tuple[str, Callable[[Doc], None], str]] = [
    ("2 unresolved env", _set("users.0.password_hash", "@env:USERA_PASSWORD"), "unresolved @env:"),
    ("2 env elsewhere", _set("vhosts.0.name", "@env:VH"), "$.vhosts[0].name: unresolved"),
    ("2 no hash", _set("users.0.password_hash", ""), "user userA: no password_hash"),
    ("2 md5", _set("users.1.hashing_algorithm", "rabbit_password_hashing_md5"), "md5 hashing is refused"),
    ("2 unknown alg", _set("users.1.hashing_algorithm", "sha1"), "hashing_algorithm must be one of"),
    ("2 template key", _set("users.0._optional", True), "template-only key"),
    ("3 guest", _set("users.0.name", "guest"), "user guest"),
    ("3 nameless", _set("users.0.name", ""), "a user without a name"),
    (
        "3 cluster id",
        _append("global_parameters", {"name": "internal_cluster_id", "value": "x"}),
        "internal_cluster_id",
    ),
    ("4 unknown user", _set("permissions.0.user", "nobody"), "permission for unknown user 'nobody'"),
    ("4 unknown vhost (perm)", _set("permissions.0.vhost", "prod"), "unknown vhost 'prod'"),
    ("4 unknown vhost (queue)", _set("queues.0.vhost", "prod"), "queue prod/orders.audit: unknown vhost"),
    ("4 unknown vhost (exchange)", _set("exchanges.0.vhost", "prod"), "exchange prod/orders.events: unknown"),
    ("4 binding source", _set("bindings.0.source", "nope"), "unknown source exchange"),
    ("4 binding destination", _set("bindings.0.destination", "nope"), "unknown destination queue"),
    (
        "4 binding to exchange",
        _append(
            "bindings",
            {"source": "orders.events", "vhost": "demo", "destination": "x", "destination_type": "exchange"},
        ),
        "unknown destination exchange",
    ),
    (
        "4 topic perm",
        _append("topic_permissions", {"user": "ghost", "vhost": "demo"}),
        "unknown user 'ghost'",
    ),
    ("5 wide open", _append("permissions", {"user": "userB", "vhost": "demo", **ALL_OPEN}), "userB: .* on"),
    (
        "6 ha policy",
        _append(
            "policies", {"name": "old", "vhost": "demo", "pattern": ".", "definition": {"ha-mode": "all"}}
        ),
        "policy old: ha-mode",
    ),
    ("shape: users not a list", lambda d: d.update(users={}), "users must be a list of objects"),
]


@pytest.mark.parametrize(("rule", "mutate", "expected"), CASES, ids=[c[0] for c in CASES])
def test_each_rule_fails(rendered: Doc, rule: str, mutate: Callable[[Doc], None], expected: str) -> None:
    doc = copy.deepcopy(rendered)
    mutate(doc)
    found = errors(doc)
    assert any(expected in e for e in found), found


@pytest.mark.parametrize(
    ("payload", "expected"),
    [
        ([], "not a JSON object"),
        ({"definitions": {"users": []}, "extra": 1}, "exactly"),
        ({"definitions": []}, "exactly"),
        ({"rabbit_version": "4.0.5"}, "not a definitions document"),
    ],
)
def test_rule1_shape(payload: Any, expected: str) -> None:
    assert any(expected in e for e in errors(payload))


def test_unknown_top_level_key_warns(rendered: Doc) -> None:
    rendered["surprise"] = 1
    assert warnings(rendered) == ["unknown top-level key 'surprise'"]


def test_allow_external_skips_binding_references(rendered: Doc) -> None:
    rendered["bindings"][0]["source"] = "defined.elsewhere"
    assert errors(rendered)
    assert errors(rendered, allow_external=True) == []


def test_default_exchange_source_is_fine(rendered: Doc) -> None:
    rendered["bindings"].append(
        {
            "source": "",
            "vhost": "demo",
            "destination": "orders.audit",
            "destination_type": "queue",
            "routing_key": "x",
        }
    )
    assert errors(rendered) == []


def test_cluster_name_only_warns(rendered: Doc) -> None:
    rendered["global_parameters"] = [{"name": "cluster_name", "value": "c1"}]
    assert errors(rendered) == []
    assert any("cluster_name" in w for w in warnings(rendered))


@pytest.mark.parametrize("tags", [["administrator"], "administrator", "monitoring,administrator"])
def test_rule5_administrator_may_have_everything_rule7_tag_forms(rendered: Doc, tags: Any) -> None:
    rendered["users"][1]["tags"] = tags
    rendered["permissions"][1].update(ALL_OPEN)
    assert errors(rendered) == []


@pytest.mark.parametrize("tags", ["monitoring", ["management"], None, 7])
def test_rule5_non_administrator_tag_forms(rendered: Doc, tags: Any) -> None:
    rendered["users"][1]["tags"] = tags
    rendered["permissions"][1].update(ALL_OPEN)
    assert any(".* on configure/write/read" in e for e in errors(rendered))


def test_partial_wide_permission_is_allowed(rendered: Doc) -> None:
    rendered["permissions"][1]["read"] = ".*"
    assert errors(rendered) == []


class TestUnboundedClassicQueues:
    def test_warns(self, rendered: Doc) -> None:
        rendered["queues"][2]["arguments"] = {"x-queue-type": "classic"}
        assert warnings(rendered) == ["queue demo/orders.dead-letter: classic with no TTL or length limit"]

    def test_no_arguments_means_classic(self, rendered: Doc) -> None:
        rendered["queues"][2].pop("arguments")
        assert len(warnings(rendered)) == 1

    def test_quorum_is_not_warned(self, rendered: Doc) -> None:
        rendered["queues"][2]["arguments"] = {"x-queue-type": "quorum"}
        assert warnings(rendered) == []

    def test_a_matching_policy_bounds_it(self, rendered: Doc) -> None:
        rendered["queues"][0]["arguments"] = {}  # orders.audit: bounded by orders-length-limit
        assert warnings(rendered) == []

    @pytest.mark.parametrize(
        "change",
        [
            {"apply-to": "exchanges"},
            {"vhost": "other"},
            {"pattern": "^nomatch$"},
            {"pattern": "("},
            {"definition": []},
        ],
    )
    def test_a_policy_that_does_not_apply(self, rendered: Doc, change: Doc) -> None:
        rendered["vhosts"].append({"name": "other"})
        rendered["queues"][0]["arguments"] = {}
        rendered["policies"][0].update(change)
        assert warnings(rendered) == ["queue demo/orders.audit: classic with no TTL or length limit"]


def test_errors_come_before_warnings_and_are_deduplicated(rendered: Doc) -> None:
    rendered["surprise"] = 1
    rendered["users"] = {}
    found = validate(rendered)
    assert [f.level for f in found] == sorted(f.level for f in found)  # "error" < "warning"
    assert len(found) == len(set(found))
