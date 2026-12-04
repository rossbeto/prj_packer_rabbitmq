import copy
from typing import Any

import pytest
from rmqdefs.diff import diff
from rmqdefs.render import render

Doc = dict[str, Any]


def test_identical_documents(rendered: Doc) -> None:
    assert diff(rendered, copy.deepcopy(rendered)) == []


def test_rotation_shows_no_hash(rendered: Doc, template: Doc) -> None:
    new = render(template, {"USERA_PASSWORD": "n1", "USERB_PASSWORD": "n2", "USERC_PASSWORD": "n3"})
    lines = diff(rendered, new)
    assert lines == [f"~ user user{x}: password rotated" for x in "ABC"]
    for u in rendered["users"] + new["users"]:
        assert not any(u["password_hash"] in line for line in lines)


def test_added_removed_and_changed(rendered: Doc) -> None:
    new = copy.deepcopy(rendered)
    new["queues"].pop(1)
    new["exchanges"].append({"name": "x", "vhost": "demo", "type": "direct"})
    new["bindings"][0]["routing_key"] = "orders.created"
    new["users"][2]["tags"] = ["monitoring", "management"]
    new["users"][2]["hashing_algorithm"] = "rabbit_password_hashing_sha512"
    new["policies"][0]["definition"] = {"max-length": 5}
    new["permissions"][0]["read"] = "^x$"
    new["vhosts"].append({"name": "v2"})
    assert diff({"definitions": rendered}, new) == [
        "~ user userC: hashing rabbit_password_hashing_sha256 -> rabbit_password_hashing_sha512, "
        "tags ['monitoring'] -> ['monitoring', 'management']",
        "+ vhost v2",
        "~ permission userA on demo: read '^$' -> '^x$'",
        "+ exchange demo/x",
        "- queue demo/orders.billing",
        "- binding demo/orders.events -> queue orders.audit ('orders.#')",
        "+ binding demo/orders.events -> queue orders.audit ('orders.created')",
        "~ policy demo/orders-length-limit: definition {'max-length': 100000} -> {'max-length': 5}",
    ]


def test_tolerates_missing_and_malformed_sections() -> None:
    assert diff({"users": "x"}, {"vhosts": [{"name": "a"}, "junk"]}) == ["+ vhost a"]


def test_rejects_non_documents(rendered: Doc) -> None:
    with pytest.raises(ValueError, match="not a definitions document"):
        diff(rendered, {"nothing": 1})
