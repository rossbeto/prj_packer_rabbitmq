import copy
import json
from pathlib import Path
from typing import Any

import pytest
from rmqdefs.render import render

REPO = Path(__file__).resolve().parents[3]
TEMPLATE = REPO / "definitions" / "definitions.template.json"
DUMMY_ENV = {"USERA_PASSWORD": "pw-A-dummy", "USERB_PASSWORD": "pw-B-dummy", "USERC_PASSWORD": "pw-C-dummy"}


@pytest.fixture
def template() -> dict[str, Any]:
    data: dict[str, Any] = json.loads(TEMPLATE.read_text())
    return data


@pytest.fixture
def rendered(template: dict[str, Any]) -> dict[str, Any]:
    """The valid fixture every validation rule starts from: the rendered template."""
    return render(copy.deepcopy(template), DUMMY_ENV)
