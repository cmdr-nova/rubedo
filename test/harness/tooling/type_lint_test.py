"""Tests for Albedo's Python AST convention linter (AL000-AL030)."""

import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from checks import lint_types
from checks.lint_types import check, check_test_policy


@pytest.mark.parametrize(
    "source,code,line",
    [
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
    ],
)
def test_rejects_ambiguous_types(source: str, code: str, line: int) -> None:
    findings = check(source)
    assert [(finding.code, finding.line) for finding in findings] == [(code, line)]
    assert findings[0].column > 0


@pytest.mark.parametrize(
    "source",
    [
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
    ],
)
def test_accepts_explicit_types(source: str) -> None:
    assert check(source) == []


def test_repeated_choices_require_named_types() -> None:
    source = (
        "from typing import Literal as Choice\n"
        "first: Choice['ready', 'failed']\n"
        "second: Choice['failed', 'ready']\n"
    )
    assert [(item.code, item.line) for item in check(source)] == [
        ("AL004", 2),
        ("AL004", 3),
    ]


def test_existing_alias_must_be_used() -> None:
    source = (
        "from typing import Literal\n"
        "type State = Literal['ready', 'failed']\n"
        "state: Literal['ready', 'failed']\n"
    )
    assert [(item.code, item.line) for item in check(source)] == [("AL004", 3)]


@pytest.mark.parametrize(
    "source",
    [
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
    ],
)
def test_named_choices_and_discriminators_are_allowed(source: str) -> None:
    assert check(source) == []


@pytest.mark.parametrize(
    "update",
    [
        "{'status': 'failed'}",
        "{'state': 'completed'}",
        "{'error': None}",
        "changes",
        "{**changes}",
    ],
)
def test_state_changes_cannot_bypass_validation(update: str) -> None:
    findings = check(f"next_record = record.model_copy(update={update})")
    assert [finding.code for finding in findings] == ["AL005"]


def test_only_copies_without_updates_are_allowed() -> None:
    assert check("record.model_copy(deep=True)") == []
    assert check("record.model_copy(update=None)") == []
    assert [
        item.code for item in check("record.model_copy(update={'name': 'renamed'})")
    ] == ["AL005"]


def test_unvalidated_construction_is_rejected() -> None:
    assert [item.code for item in check("Settings.model_construct(**values)")] == [
        "AL006"
    ]
    assert check("Config.model_validate(values)") == []


def test_rebinding_checked_import_is_rejected() -> None:
    source = "from typing import Any\nAny = int\n"
    assert [item.code for item in check(source)] == ["AL007"]


@pytest.mark.parametrize(
    "source,codes",
    [
        ("from typing import Any\nx: Any | None", ["AL008"]),
        ("from typing import Any, Optional\nx: Optional[Any]", ["AL008"]),
        ("from typing import Any, Union\nx: Union[int, Any]", ["AL008"]),
        ("from typing import Any\nx: dict[str, Any]", ["AL021"]),
        ("x: object | None = None", []),
    ],
)
def test_any_union_alternative_al008(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


def test_noqa_suppression_and_unused_al000() -> None:
    assert check("MISSING = object()  # noqa: AL001") == []
    assert [item.code for item in check("x = 1  # noqa: AL001")] == ["AL000"]
    assert [
        item.code for item in check("MISSING = object()  # noqa: AL001, AL001")
    ] == ["AL000"]


@pytest.mark.parametrize(
    "source,codes",
    [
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
                "with suppress(Exception):  # noqa: AL010 -- best effort\n    pass"
            ),
            [],
        ),
    ],
)
def test_blind_suppress_al010(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        ("from typing import Any\nx: Any = 1", ["AL011"]),
        ("from typing import Any\nclass C:\n    x: Any", ["AL011"]),
        ("from typing import Any\nx: dict[str, Any] = {}", ["AL021"]),
        ("x: object = 1", []),
        ("from typing import Any\nx: Any = 1  # noqa: AL011", []),
    ],
)
def test_bare_any_variable_al011(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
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
    ],
)
def test_pydantic_class_kwargs_al012(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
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
    ],
)
def test_pep695_type_alias_al013(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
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
    ],
)
def test_sentinel_identity_al014(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


def test_cross_module_literal_al015() -> None:
    known: dict[tuple[str, ...], str] = {("failed", "unknown"): "albedo_api.Outcome"}
    assert [
        item.code
        for item in check(
            "from typing import Literal\n"
            "def f(x: Literal['failed', 'unknown']) -> None:\n    pass",
            known_literals=known,
        )
    ] == ["AL015"]
    assert (
        check(
            "from typing import Literal\n"
            "type CustomOutcome = Literal['failed', 'unknown']",
            known_literals=known,
        )
        == []
    )
    assert (
        check(
            "from typing import Literal\n"
            "x: Literal['failed', 'unknown']  # noqa: AL015",
            known_literals=known,
        )
        == []
    )


@pytest.mark.parametrize(
    "source,codes",
    [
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
    ],
)
def test_module_logger_al016(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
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
    ],
)
def test_frozen_hidden_mutable_al018(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        ("assert x is not None", []),
        ("assert x is not None and y is not None", []),
        ("assert isinstance(x, dict)", []),
        ("assert isinstance(x, int) and y is not None", []),
        ("assert len(x) <= 10", ["AL019"]),
        ("assert x == 1", ["AL019"]),
        ("assert x", ["AL019"]),
        ("assert len(x) <= 10  # noqa: AL019", []),
    ],
)
def test_narrowing_assert_al019(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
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
    ],
)
def test_type_checking_blocks_al020(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


def test_str_enum_named_literal_al015() -> None:
    aliases = lint_types.named_literal_aliases(
        "from enum import StrEnum\n"
        "class Outcome(StrEnum):\n"
        "    OK = 'ok'\n"
        "    FAIL = 'fail'\n",
        module="albedo_api",
    )
    assert aliases == {("fail", "ok"): "albedo_api.Outcome"}
    assert [
        item.code
        for item in check(
            "from typing import Literal\n"
            "def f(x: Literal['ok', 'fail']) -> None:\n    pass",
            known_literals=aliases,
        )
    ] == ["AL015"]


@pytest.mark.parametrize(
    "source,codes",
    [
        (
            "from typing import Any\ndef f(x: list[Any]) -> None:\n    pass",
            ["AL021"],
        ),
        (
            "from typing import Any\ndef f() -> dict[str, Any]:\n    return {}",
            ["AL021"],
        ),
        (
            (
                "from typing import Any\n"
                "def f(x: list[Any]) -> None:  # noqa: AL021\n    pass"
            ),
            [],
        ),
        ("def f(x: list[object]) -> None:\n    pass", []),
    ],
)
def test_nested_any_al021(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        (
            (
                "from collections.abc import Callable\n"
                "def f(cb: Callable[..., int]) -> None:\n    pass"
            ),
            ["AL022"],
        ),
        (
            (
                "from typing import Callable\n"
                "def f(cb: Callable[[int], str]) -> None:\n    pass"
            ),
            [],
        ),
        (
            (
                "from collections.abc import Callable\n"
                "def f(cb: Callable[..., int]) -> None:  # noqa: AL022\n    pass"
            ),
            [],
        ),
    ],
)
def test_callable_ellipsis_al022(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        ("Model.model_validate(item.model_dump())", ["AL025"]),
        ("Model.model_validate({**item.model_dump(), 'x': 1})", ["AL025"]),
        ("Thing(**dict(a=1, b=2))", ["AL025"]),
        ("Thing(a=1, b=2)", []),
        ("Model.model_validate(payload)", []),
        ("Thing(**dict(a=1))  # noqa: AL025", []),
    ],
)
def test_type_erasing_roundtrip_al025(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        (
            (
                "from dataclasses import dataclass\n"
                "@dataclass\nclass C:\n    extra: dict[str, object]\n"
            ),
            ["AL026"],
        ),
        (
            (
                "from pydantic import BaseModel\n"
                "class M(BaseModel):\n    extra: dict[str, object] | None = None\n"
            ),
            ["AL026"],
        ),
        (
            (
                "from dataclasses import dataclass\n"
                "@dataclass\nclass C:\n    extra: dict[str, str]\n"
            ),
            [],
        ),
        (
            "class Plain:\n    extra: dict[str, object]\n",
            [],
        ),
        (
            (
                "from dataclasses import dataclass\n"
                "@dataclass\nclass C:\n"
                "    extra: dict[str, object]  # noqa: AL026\n"
            ),
            [],
        ),
    ],
)
def test_object_mapping_field_al026(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        ("from typing import cast\nx = cast(int, y)", ["AL027"]),
        ("import typing\nx = typing.cast('str', y)", ["AL027"]),
        (
            "from typing import cast\nx = cast(int, y)  # noqa: AL027 -- narrowed",
            [],
        ),
        ("x = int(y)", []),
    ],
)
def test_typing_cast_al027(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        ("try:\n    work()\nexcept Exception:  # noqa: BLE001\n    pass\n", ["AL028"]),
        (
            "try:\n    work()\nexcept Exception:  # noqa: BLE001, S110\n    pass\n",
            ["AL028"],
        ),
        (
            (
                "try:\n    work()\nexcept Exception:  # noqa: BLE001  # trailing hash\n"
                "    pass\n"
            ),
            ["AL028"],
        ),
        (
            "try:\n    work()\nexcept Exception:  # noqa: BLE001 --   \n    pass\n",
            ["AL028"],
        ),
        (
            (
                "try:\n    work()\n"
                "except Exception:  # noqa: BLE001 -- isolate plugin\n"
                "    pass\n"
            ),
            [],
        ),
        (
            (
                "try:\n    work()\n"
                "except Exception:  # noqa: BLE001, S110 -- best effort cleanup\n"
                "    pass\n"
            ),
            [],
        ),
        ("subprocess.run(argv)  # noqa: S603\n", ["AL028"]),
        ("subprocess.run(argv)  # noqa: S603 -- vetted argv list\n", []),
        (
            (
                "from contextlib import suppress\n"
                "with suppress(Exception):  # noqa: AL010\n    pass\n"
            ),
            ["AL028"],
        ),
        (
            "from typing import cast\nx = cast(int, y)  # noqa: AL027\n",
            ["AL028"],
        ),
        (
            "try:\n    work()\nexcept Exception:  # noqa: BLE001, AL028\n    pass\n",
            ["AL000", "AL028"],
        ),
        (
            (
                "from contextlib import suppress\n"
                "with suppress(Exception):  # noqa: AL010, AL028\n    pass\n"
            ),
            ["AL000", "AL028"],
        ),
        (
            "x = 1  # noqa: AL010 -- unused suppression still flagged\n",
            ["AL000"],
        ),
        (
            (
                "from contextlib import suppress\n"
                "with suppress(Exception):  # noqa: AL010, AL010 -- duplicate\n"
                "    pass\n"
            ),
            ["AL000"],
        ),
        ("x = 1  # noqa: SIM105\n", []),
    ],
)
def test_high_risk_noqa_requires_reason_al028(source: str, codes: list[str]) -> None:
    assert [item.code for item in check(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        (
            "import pytest\n@pytest.fixture\ndef sample() -> int:\n    return 1\n",
            ["AL029"],
        ),
        (
            (
                "import pytest as pt\n"
                "@pt.fixture(scope='module')\n"
                "def sample() -> int:\n    return 1\n"
            ),
            ["AL029"],
        ),
        (
            (
                "from pytest import fixture\n"
                "@fixture\n"
                "def sample() -> int:\n    return 1\n"
            ),
            ["AL029", "AL029"],
        ),
        (
            (
                "from pytest import fixture as fx\n"
                "@fx(autouse=True)\n"
                "def sample() -> int:\n    return 1\n"
            ),
            ["AL029", "AL029"],
        ),
        ("from pytest import fixture\n", ["AL029"]),
        ("import pytest\nsample = pytest.fixture(lambda: 1)\n", ["AL029"]),
        (
            (
                "import pytest\n"
                "@pytest.mark.parametrize('x', [1, 2])\n"
                "def test_ok(x: int, tmp_path: object) -> None:\n"
                "    assert x > 0 and tmp_path is not None\n"
            ),
            [],
        ),
        (
            (
                "def fixture(fn):\n    return fn\n"
                "@fixture\n"
                "def helper() -> int:\n    return 1\n"
            ),
            [],
        ),
        (
            ("from typing import Any\nx: Any = 1  # noqa: BLE001\n"),
            [],
        ),
    ],
)
def test_rejects_pytest_fixtures_al029(source: str, codes: list[str]) -> None:
    assert [item.code for item in check_test_policy(source)] == codes


@pytest.mark.parametrize(
    "source,codes",
    [
        ("import time\ntime.sleep(0.1)\n", ["AL030"]),
        ("import time as t\nt.sleep(0.1)\n", ["AL030"]),
        ("from time import sleep\nsleep(0.1)\n", ["AL030"]),
        ("from time import sleep as s\ns(0.1)\n", ["AL030"]),
        ("import time\ntime.sleep(0.1)  # noqa: AL030\n", ["AL028"]),
        ("import time\ntime.sleep(0.1)  # noqa: AL030 --   \n", ["AL028"]),
        ("import time\ntime.sleep(0.1)  # noqa: AL030, AL028\n", ["AL000", "AL028"]),
        ("x = 1  # noqa: AL030 -- unused\n", ["AL000"]),
        ("import time\ntime.sleep(0.1)  # noqa: AL030 -- poll interval\n", []),
        ("from time import sleep as s\ns(0.1)  # noqa: AL030 -- poll interval\n", []),
        ("def sleep(seconds: float) -> None:\n    pass\nsleep(0.1)\n", []),
        ("import asyncio\nasync def f() -> None:\n    await asyncio.sleep(0.1)\n", []),
    ],
)
def test_rejects_unreasoned_time_sleep_al030(source: str, codes: list[str]) -> None:
    assert [item.code for item in check_test_policy(source)] == codes


def test_sleep_policy_scopes_to_test_suites(tmp_path: Path) -> None:
    e2e_test = tmp_path / "e2e" / "sample_test.py"
    e2e_test.parent.mkdir(parents=True)
    e2e_test.write_text("import time\ntime.sleep(0.1)\n", encoding="utf-8")

    harness_test = tmp_path / "test" / "harness" / "sample_test.py"
    harness_test.parent.mkdir(parents=True)
    harness_test.write_text(
        "import time\ntime.sleep(0.1)  # noqa: AL030 -- poll interval\n",
        encoding="utf-8",
    )

    ext_test = tmp_path / "extensions" / "demo" / "e2e" / "demo_test.py"
    ext_test.parent.mkdir(parents=True)
    ext_test.write_text(
        "from time import sleep as s\ns(0.1)  # noqa: AL030 -- poll interval\n",
        encoding="utf-8",
    )

    manual_probe = tmp_path / "test" / "manual" / "probe.py"
    manual_probe.parent.mkdir(parents=True)
    manual_probe.write_text("import time\ntime.sleep(1)\n", encoding="utf-8")

    perf_bench = tmp_path / "perf" / "bench.py"
    perf_bench.parent.mkdir(parents=True)
    perf_bench.write_text("import time\ntime.sleep(1)\n", encoding="utf-8")

    assert lint_types._check_test_policy_files(tmp_path) is True
    e2e_test.write_text(
        "import time\ntime.sleep(0.1)  # noqa: AL030 -- poll interval\n",
        encoding="utf-8",
    )
    assert lint_types._check_test_policy_files(tmp_path) is False


def test_rejects_conftest_and_scans_test_roots(tmp_path: Path) -> None:
    conftest = tmp_path / "test" / "harness" / "conftest.py"
    conftest.parent.mkdir(parents=True)
    conftest.write_text("", encoding="utf-8")
    ext_test = tmp_path / "extensions" / "demo" / "e2e" / "demo_test.py"
    ext_test.parent.mkdir(parents=True)
    ext_test.write_text(
        "import pytest as pt\n@pt.fixture\ndef bad() -> int:\n    return 1\n",
        encoding="utf-8",
    )
    perf_test = tmp_path / "perf" / "bench.py"
    perf_test.parent.mkdir(parents=True)
    perf_test.write_text("x = 1\n", encoding="utf-8")

    paths = lint_types.test_policy_paths(tmp_path)
    assert paths == sorted([conftest, ext_test, perf_test])
    assert [item.code for item in check_test_policy("", path=conftest)] == ["AL029"]
    assert lint_types._check_test_policy_files(tmp_path) is True


def test_production_sources_pass() -> None:
    scanned = {
        path.relative_to(lint_types.ROOT).as_posix()
        for path in lint_types.source_paths()
    }
    assert {
        "packages/albedo_file/priv/contained_read.py",
        "scripts/api-reference.py",
    }.issubset(scanned)
    test_scanned = {
        path.relative_to(lint_types.ROOT).as_posix()
        for path in lint_types.test_policy_paths()
    }
    assert "test/harness/tooling/type_lint_test.py" in test_scanned
    assert lint_types.main() == 0
