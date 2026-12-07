"""Tests for Albedo's Python AST convention linter (AL000-AL019)."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import lint_types
from lint_types import check


class TypeLintTests(unittest.TestCase):
    def test_rejects_ambiguous_types(self) -> None:
        cases = [
            ("MISSING = object()", "AL001", 1),
            ("_MISSING = object()", "AL001", 1),
            ("import builtins as b\nMISSING: object = b.object()", "AL001", 2),
            (
                (
                    "from enum import StrEnum as Codes, auto\n"
                    "class Code(Codes):\n    FAILED = auto()"
                ),
                "AL003",
                3,
            ),
            (
                "import enum\nclass Code(enum.StrEnum):\n    FAILED = make_value()",
                "AL003",
                3,
            ),
            (
                (
                    "from enum import StrEnum, auto\nclass Code(StrEnum):\n"
                    "    _FAILED = auto()"
                ),
                "AL003",
                3,
            ),
        ]
        for source, code, line in cases:
            with self.subTest(source=source):
                findings = check(source)
                self.assertEqual(
                    [(finding.code, finding.line) for finding in findings],
                    [(code, line)],
                )
                self.assertGreater(findings[0].column, 0)

    def test_accepts_explicit_types(self) -> None:
        cases = [
            "from enum import Enum, auto\nclass Phase(Enum):\n    RUNNING = auto()",
            (
                "from enum import StrEnum\nclass Code(StrEnum):\n"
                "    FAILED = 'failed'\n    _ignore_ = ['helper']"
            ),
            (
                "from enum import StrEnum\nclass Code(StrEnum):\n"
                "    label: str\n    FAILED = 'failed'"
            ),
            "instance = object()",
            "def object(): return 1\nVALUE = object()",
        ]
        for source in cases:
            with self.subTest(source=source):
                self.assertEqual(check(source), [])

    def test_repeated_choices_require_named_types(self) -> None:
        source = (
            "from typing import Literal as Choice\n"
            "first: Choice['ready', 'failed']\n"
            "second: Choice['failed', 'ready']\n"
        )
        self.assertEqual(
            [(item.code, item.line) for item in check(source)],
            [("AL004", 2), ("AL004", 3)],
        )

    def test_existing_alias_must_be_used(self) -> None:
        source = (
            "from typing import Literal\n"
            "type State = Literal['ready', 'failed']\n"
            "state: Literal['ready', 'failed']\n"
        )
        self.assertEqual(
            [(item.code, item.line) for item in check(source)], [("AL004", 3)]
        )

    def test_named_choices_and_discriminators_are_allowed(self) -> None:
        cases = [
            (
                "from typing import Literal\n"
                "type State = Literal['ready', 'failed']\n"
                "first: State\nsecond: State"
            ),
            (
                "from typing import Literal\n"
                "type FirstState = Literal['ready', 'failed']\n"
                "type UnrelatedState = Literal['ready', 'failed']"
            ),
            (
                "from typing import Literal\n"
                "first: Literal['ready']\nsecond: Literal['ready']"
            ),
        ]
        for source in cases:
            with self.subTest(source=source):
                self.assertEqual(check(source), [])

    def test_state_changes_cannot_bypass_validation(self) -> None:
        for update in [
            "{'status': 'failed'}",
            "{'state': 'completed'}",
            "{'error': None}",
            "changes",
            "{**changes}",
        ]:
            with self.subTest(update=update):
                findings = check(f"next_record = record.model_copy(update={update})")
                self.assertEqual([finding.code for finding in findings], ["AL005"])

    def test_only_copies_without_updates_are_allowed(self) -> None:
        self.assertEqual(check("record.model_copy(deep=True)"), [])
        self.assertEqual(check("record.model_copy(update=None)"), [])
        self.assertEqual(
            [
                item.code
                for item in check("record.model_copy(update={'name': 'renamed'})")
            ],
            ["AL005"],
        )

    def test_unvalidated_construction_is_rejected(self) -> None:
        self.assertEqual(
            [item.code for item in check("Settings.model_construct(**values)")],
            ["AL006"],
        )
        self.assertEqual(check("Config.model_validate(values)"), [])

    def test_rebinding_checked_import_is_rejected(self) -> None:
        source = "from typing import Any\nAny = int\n"
        self.assertEqual([item.code for item in check(source)], ["AL007"])

    def test_any_union_alternative_al008(self) -> None:
        cases = [
            ("from typing import Any\nx: Any | None", ["AL008"]),
            ("from typing import Any, Optional\nx: Optional[Any]", ["AL008"]),
            ("from typing import Any, Union\nx: Union[int, Any]", ["AL008"]),
            ("from typing import Any\nx: dict[str, Any]", []),
            ("x: object | None = None", []),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_noqa_suppression_and_unused_al000(self) -> None:
        self.assertEqual(
            check("MISSING = object()  # noqa: AL001"),
            [],
        )
        self.assertEqual(
            [item.code for item in check("x = 1  # noqa: AL001")],
            ["AL000"],
        )
        self.assertEqual(
            [item.code for item in check("MISSING = object()  # noqa: AL001, AL001")],
            ["AL000"],
        )

    def test_blind_suppress_al010(self) -> None:
        cases = [
            (
                "from contextlib import suppress\nwith suppress(Exception):\n    pass",
                ["AL010"],
            ),
            (
                "import contextlib\nwith contextlib.suppress(BaseException):\n    pass",
                ["AL010"],
            ),
            ("from contextlib import suppress\nwith suppress(OSError):\n    pass", []),
            (
                (
                    "from contextlib import suppress\n"
                    "with suppress(Exception):  # noqa: AL010\n    pass"
                ),
                [],
            ),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_bare_any_variable_al011(self) -> None:
        cases = [
            ("from typing import Any\nx: Any = 1", ["AL011"]),
            ("from typing import Any\nclass C:\n    x: Any", ["AL011"]),
            ("from typing import Any\nx: dict[str, Any] = {}", []),
            ("x: object = 1", []),
            ("from typing import Any\nx: Any = 1  # noqa: AL011", []),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_pydantic_class_kwargs_al012(self) -> None:
        cases = [
            ("class M(BaseModel, frozen=True):\n    pass", ["AL012"]),
            (
                "class M(Sub, extra='forbid', hide_input_in_errors=True):\n    pass",
                ["AL012"],
            ),
            (
                (
                    "from pydantic import BaseModel, ConfigDict\n"
                    "class M(BaseModel):\n    model_config = ConfigDict(frozen=True)"
                ),
                [],
            ),
            ("class Args(TypedDict, total=False):\n    x: int", []),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_pep695_type_alias_al013(self) -> None:
        cases = [
            ("from typing import Annotated\nPath = Annotated[str, 'abs']", ["AL013"]),
            (
                (
                    "from typing import Literal, TypeAlias\n"
                    "State: TypeAlias = Literal['a', 'b']"
                ),
                ["AL013"],
            ),
            ("from typing import Annotated\ntype Path = Annotated[str, 'abs']", []),
            (
                (
                    "from typing import Annotated\n"
                    "Path = Annotated[str, 'abs']  # noqa: AL013"
                ),
                [],
            ),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_sentinel_identity_al014(self) -> None:
        cases = [
            ("_MISSING = sentinel('_MISSING')\ny = x == _MISSING", ["AL014"]),
            (
                "_MISSING = sentinel('_MISSING')\ndef f(x):\n    return x != _MISSING",
                ["AL014"],
            ),
            (
                "_MISSING = sentinel('_MISSING')\ndef f(x):\n    return x is _MISSING",
                [],
            ),
            (
                (
                    "_MISSING = sentinel('_MISSING')\n"
                    "def f(_MISSING):\n    return _MISSING == 1"
                ),
                [],
            ),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_cross_module_literal_al015(self) -> None:
        known: dict[tuple[str, ...], str] = {
            ("failed", "unknown"): "albedo_api.Outcome"
        }
        self.assertEqual(
            [
                item.code
                for item in check(
                    "from typing import Literal\n"
                    "def f(x: Literal['failed', 'unknown']) -> None:\n    pass",
                    known_literals=known,
                )
            ],
            ["AL015"],
        )
        self.assertEqual(
            check(
                "from typing import Literal\n"
                "type CustomOutcome = Literal['failed', 'unknown']",
                known_literals=known,
            ),
            [],
        )
        self.assertEqual(
            check(
                "from typing import Literal\n"
                "x: Literal['failed', 'unknown']  # noqa: AL015",
                known_literals=known,
            ),
            [],
        )

    def test_module_logger_al016(self) -> None:
        cases = [
            ("import logging\n_LOGGER = logging.getLogger(__name__)", []),
            ("import logging\nlogger = logging.getLogger(__name__)", ["AL016"]),
            ("import logging\n_log = logging.getLogger(__name__)", ["AL016"]),
            (
                "import logging\ndef f():\n    logging.getLogger(__name__).info('hi')",
                ["AL016"],
            ),
            (
                (
                    "import logging\ndef f():\n"
                    "    logging.getLogger('uvicorn').setLevel(logging.INFO)"
                ),
                [],
            ),
            ("import logging\n_LOGGER = logging.getLogger(LOGGER_NAME)", []),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_frozen_hidden_mutable_al018(self) -> None:
        cases = [
            (
                (
                    "from dataclasses import dataclass, field\n"
                    "@dataclass(frozen=True)\nclass C:\n"
                    "    _items: set[int] = field(default_factory=set, init=False)"
                ),
                ["AL018"],
            ),
            (
                (
                    "from dataclasses import dataclass, field\n"
                    "@dataclass(frozen=True)\nclass C:\n"
                    "    _items: dict[str, int] = "
                    "field(default_factory=dict, init=False)"
                ),
                ["AL018"],
            ),
            (
                (
                    "from dataclasses import dataclass, field\n"
                    "@dataclass\nclass C:\n"
                    "    _items: set[int] = field(default_factory=set, init=False)"
                ),
                [],
            ),
            (
                (
                    "from dataclasses import dataclass, field\n"
                    "@dataclass(frozen=True)\nclass C:\n"
                    "    items: tuple[int, ...] = field(default_factory=tuple)"
                ),
                [],
            ),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_narrowing_assert_al019(self) -> None:
        cases = [
            ("assert x is not None", []),
            ("assert x is not None and y is not None", []),
            ("assert isinstance(x, dict)", []),
            ("assert isinstance(x, int) and y is not None", []),
            ("assert len(x) <= 10", ["AL019"]),
            ("assert x == 1", ["AL019"]),
            ("assert x", ["AL019"]),
            ("assert len(x) <= 10  # noqa: AL019", []),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_type_checking_blocks_al020(self) -> None:
        cases = [
            (
                "from typing import TYPE_CHECKING\nif TYPE_CHECKING:\n    import os\n",
                ["AL020"],
            ),
            (
                "import typing\nif typing.TYPE_CHECKING:\n    import os\n",
                ["AL020"],
            ),
            (
                (
                    "from typing import TYPE_CHECKING\n"
                    "if TYPE_CHECKING:  # noqa: AL020\n    import os\n"
                ),
                [],
            ),
            (
                (
                    "from typing import TYPE_CHECKING\n"
                    "class C:\n"
                    "    if TYPE_CHECKING:\n"
                    "        x: int\n"
                ),
                [],
            ),
            (
                "lazy import os\n",
                [],
            ),
        ]
        for source, codes in cases:
            with self.subTest(source=source):
                self.assertEqual([item.code for item in check(source)], codes)

    def test_production_sources_pass(self) -> None:
        scanned = {
            path.relative_to(lint_types.ROOT).as_posix()
            for path in lint_types.source_paths()
        }
        self.assertTrue(
            {
                "packages/albedo_file/priv/contained_read.py",
                "scripts/api-reference.py",
            }.issubset(scanned)
        )
        self.assertEqual(lint_types.main(), 0)


if __name__ == "__main__":
    unittest.main()
