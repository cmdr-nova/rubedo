"""docs_drift keeps bundled skills self-contained inside apps/albedo/priv/skills/.

Bundled skills ship inside the daemon archive without the repository root, so a
relative link that resolves into robot-docs/ or docs/ passes a plain existence
check in the checkout and breaks in the shipped package. These tests check link
containment directly against synthetic skill trees.
"""

from pathlib import Path

import pytest

from checks import docs_drift


def _write(root: Path, relative: str, content: str) -> Path:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    return path


def test_bundled_skill_link_escaping_priv_skills_is_rejected(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(docs_drift, "ROOT", tmp_path)
    _write(tmp_path, "robot-docs/prompts.md", "# Prompts\n")
    skill_ref = _write(
        tmp_path,
        "apps/albedo/priv/skills/demo/references/detail.md",
        "# Detail\n\nSee [prompts](../../../../../../robot-docs/prompts.md).\n",
    )
    problems: list[str] = []
    docs_drift._check_page_links(
        skill_ref, (tmp_path / "docs/api-reference.html").resolve(), problems
    )
    assert len(problems) == 1
    assert "escapes apps/albedo/priv/skills/" in problems[0]


def test_bundled_skill_link_to_generated_api_ref_is_rejected(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(docs_drift, "ROOT", tmp_path)
    skill_doc = _write(
        tmp_path,
        "apps/albedo/priv/skills/demo/SKILL.md",
        "# Demo\n\nSee [api](../../../../../docs/api-reference.html).\n",
    )
    problems: list[str] = []
    docs_drift._check_page_links(
        skill_doc, (tmp_path / "docs/api-reference.html").resolve(), problems
    )
    assert len(problems) == 1
    assert "escapes apps/albedo/priv/skills/" in problems[0]


def test_bundled_skill_allows_contained_links_anchors_and_external_urls(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(docs_drift, "ROOT", tmp_path)
    _write(
        tmp_path,
        "apps/albedo/priv/skills/demo/references/detail.md",
        "# Detail\n\n## Details\n",
    )
    skill_doc = _write(
        tmp_path,
        "apps/albedo/priv/skills/demo/SKILL.md",
        (
            "# Demo\n\n"
            "## Usage\n\n"
            "See [detail](references/detail.md#details), [usage](#usage), "
            "and [site](https://example.com).\n"
        ),
    )
    problems: list[str] = []
    docs_drift._check_page_links(
        skill_doc, (tmp_path / "docs/api-reference.html").resolve(), problems
    )
    assert problems == []


def test_invalid_cli_flag_in_contributor_docs_and_skills_fails(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(docs_drift, "ROOT", tmp_path)
    _write(tmp_path, "cli/internal/cli/flags.go", 'const f = "no-open"\n')
    _write(tmp_path, "cli/cmd/main.go", 'const g = "stop"\n')
    _write(
        tmp_path,
        "AGENTS.md",
        (
            "Run `albedo web --no-open`, `albedo daemon --stop`, "
            "and `albedo --bogus-agents-flag`.\n"
        ),
    )
    _write(
        tmp_path,
        "robot-docs/testing.md",
        (
            "# Testing\n\n"
            "Run `albedo web --bogus-wiki-flag`.\n"
            "Unchecked `/not-a-command` and `apps/nonexistent` stay out of scope.\n"
        ),
    )
    _write(
        tmp_path,
        "apps/albedo/priv/skills/demo/SKILL.md",
        "# Demo\n\nRun `albedo daemon --bogus-skill-flag`.\n",
    )
    problems: list[str] = []
    docs_drift.check_contributor_and_skill_flags(problems)
    assert sorted(problems) == [
        "AGENTS.md: --bogus-agents-flag is not a flag the CLI defines",
        (
            "apps/albedo/priv/skills/demo/SKILL.md: "
            "--bogus-skill-flag is not a flag the CLI defines"
        ),
        "robot-docs/testing.md: --bogus-wiki-flag is not a flag the CLI defines",
    ]
