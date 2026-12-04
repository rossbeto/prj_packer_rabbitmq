"""The portfolio card (phase 011) against the rules of the portfolio site's card parser.

The site (prj_porfolio_mk) refuses a card with a missing, empty, repeated or unknown `##`
section, a multi-line title over 60 characters, a `[...]` gap that is not a link, an image that
is not a listed local file, or a summary over 160 characters. This mirrors those rules, so the
card is known to sync before it is handed over. The numbers the card quotes are checked against
the repository where they can be.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest
import yaml

from tests.policy.conftest import ROOT

DOCS = ROOT / "docs"
CARD = DOCS / "portfolio-card.md"
WRITEUP = DOCS / "write-up.md"
SECTIONS = ("Title", "Pitch", "Media", "Highlights", "Tech stack", "Links")
GAP = re.compile(r"\[[^\]]*\](?!\()")  # the site's no_placeholder rule
IMAGE = re.compile(r"!\[([^\]]*)\]\(([^)\s]+)\)")
LINK = re.compile(r"(?<!!)\[[^\]]*\]\(([^)\s]+)\)")


def sections() -> dict[str, str]:
    found: dict[str, str] = {}
    current = None
    for line in CARD.read_text().splitlines():
        if m := re.match(r"^## (.+)$", line):
            current = m.group(1).strip()
            assert current in SECTIONS, f"unknown section {current!r}"
            assert current not in found, f"repeated section {current!r}"
            found[current] = ""
        elif current:
            found[current] += line + "\n"
    return {k: v.strip() for k, v in found.items()}


def meta_block() -> dict[str, object]:
    m = re.search(r"```yaml\n(.*?)```", WRITEUP.read_text(), re.S)
    assert m, "write-up.md has a yaml block"
    entries = yaml.safe_load(m.group(1))
    assert isinstance(entries, list)
    assert len(entries) == 1
    entry = entries[0]
    assert isinstance(entry, dict)
    return entry


def test_exactly_the_six_sections_none_empty() -> None:
    found = sections()
    assert tuple(found) == SECTIONS
    assert all(found.values())


def test_title_is_one_line_of_at_most_60() -> None:
    title = sections()["Title"]
    assert "\n" not in title
    assert len(title) <= 60, len(title)


def test_no_h3_and_no_gaps() -> None:
    text = CARD.read_text()
    assert not re.search(r"^###", text, re.M)
    body = "\n".join(sections().values())
    assert not GAP.search(body), GAP.search(body)


def test_images_are_listed_local_small_and_described() -> None:
    media = meta_block()["media"]
    assert isinstance(media, list)
    images = IMAGE.findall(CARD.read_text())
    assert images
    for alt, target in images:
        assert alt.strip(), f"{target}: no alt text"
        assert not re.match(r"^[a-z]+:", target), f"{target}: no hotlinks"
        assert target in media, f"{target} is not in the projects.yml media list"
        path = DOCS / target
        assert path.is_file()
        assert path.stat().st_size <= 300 * 1024
    assert sorted(media) == sorted(t for _, t in images)


@pytest.mark.parametrize("svg", sorted((DOCS / "media").glob("*.svg")), ids=lambda p: p.name)
def test_svgs_have_a_title_and_a_description(svg: Path) -> None:
    text = svg.read_text()
    assert 'role="img"' in text
    assert "<title" in text
    assert "<desc" in text


def test_links_are_absolute_into_the_public_repo() -> None:
    repo = meta_block()["repo"]
    for target in LINK.findall(sections()["Links"]):
        assert target.startswith(f"https://github.com/{repo}"), target
        assert "<" not in target


def test_meta_block_follows_the_site_schema() -> None:
    entry = meta_block()
    assert entry["slug"] == "packer-hardened-rabbitmq-ami"
    assert re.fullmatch(r"[a-z0-9][a-z0-9-]*", str(entry["slug"]))
    assert entry["mode"] == "local"
    assert entry["repo_public"] is True
    assert entry["card"] == "portfolio-card.md"
    assert re.fullmatch(r"[\w.-]+/[\w.-]+", str(entry["repo"]))
    meta = entry["meta"]
    assert isinstance(meta, dict)
    assert set(meta) <= {"summary", "stage", "kind", "image", "image_alt", "tags", "featured", "order"}
    summary = str(meta["summary"])
    assert 0 < len(summary) <= 160, len(summary)
    assert not GAP.search(summary)
    assert meta["stage"] in {"active", "done"}
    tags = meta["tags"]
    assert isinstance(tags, list)
    assert 1 <= len(tags) <= 8


def test_quoted_numbers_match_the_repository() -> None:
    """The counts the card and the figure quote, where the repository can prove them."""
    card = CARD.read_text()
    ladder = (DOCS / "media" / "verification-ladder.svg").read_text()
    bats = sum(
        len(re.findall(r"^@test ", p.read_text(), re.M)) for p in (ROOT / "tests" / "bats").glob("*.bats")
    )
    tf_runs = sum(
        len(re.findall(r'^run "', p.read_text(), re.M)) for p in (ROOT / "infra").glob("*/tests/*.tftest.hcl")
    )
    scenarios = len([p for p in (ROOT / "tests" / "container" / "in").glob("[0-9]*.sh")])
    controls = len(re.findall(r"^\| \d+ \|", (DOCS / "security-controls.md").read_text(), re.M))
    assert f"· {bats} ·" in card, f"bats count {bats} not in the card"
    assert f">{bats}<" in ladder
    assert f"· {tf_runs} |" in card
    assert f">{tf_runs}<" in ladder
    assert f"| {scenarios} |" in card
    assert f">{scenarios}<" in ladder
    assert f"{controls} controls" in WRITEUP.read_text()
