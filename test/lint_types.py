"""Check Albedo's Python type, sentinel, and state conventions without imports."""

import ast
import io
import re
import sys
import tokenize
from collections import defaultdict
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from pathlib import Path

from type_lint_scopes import Scopes

ROOT = Path(__file__).resolve().parent.parent
_NOQA_RE = re.compile(
    r"#\s*noqa\s*:\s*([A-Za-z0-9_]+(?:\s*,\s*[A-Za-z0-9_]+)*)",
    re.IGNORECASE,
)
_AL_CODE_RE = re.compile(r"^AL\d{3}$")


@dataclass(frozen=True)
class Finding:
    line: int
    column: int
    code: str
    message: str


def _parse_suppressions(source: str) -> dict[int, list[tuple[str, int]]]:
    """Return ALxxx noqa directives by 1-based line number."""
    suppressions: dict[int, list[tuple[str, int]]] = defaultdict(list)
    tokens = tokenize.generate_tokens(io.StringIO(source).readline)
    for token in tokens:
        if token.type != tokenize.COMMENT:
            continue
        match = _NOQA_RE.search(token.string)
        if match is None:
            continue
        raw_codes = re.split(r"[\s,]+", match.group(1).strip())
        line = token.start[0]
        column = token.start[1] + match.start() + 1
        for raw in raw_codes:
            code = raw.upper()
            if _AL_CODE_RE.match(code):
                suppressions[line].append((code, column))
    return suppressions


def _apply_suppressions(source: str, findings: list[Finding]) -> list[Finding]:
    suppressions = _parse_suppressions(source)
    if not suppressions:
        return findings
    used: set[tuple[int, str]] = set()
    kept: list[Finding] = []
    for finding in findings:
        line_codes = {code for code, _ in suppressions.get(finding.line, ())}
        if finding.code in line_codes:
            used.add((finding.line, finding.code))
        else:
            kept.append(finding)
    seen: set[tuple[int, str]] = set()
    for line, entries in suppressions.items():
        for code, column in entries:
            key = (line, code)
            if key not in used or key in seen:
                kept.append(
                    Finding(
                        line,
                        column,
                        "AL000",
                        f"Unused noqa directive for {code}.",
                    )
                )
            seen.add(key)
    return kept


def _unpacked_update(value: ast.expr) -> bool:
    if not isinstance(value, ast.Dict):
        return True
    for key, item in zip(value.keys, value.values, strict=True):
        if key is None:
            if _unpacked_update(item):
                return True
        elif not isinstance(key, ast.Constant) or not isinstance(key.value, str):
            return True
        elif key.value == "update" and not (
            isinstance(item, ast.Constant) and item.value is None
        ):
            return True
    return False


_PYDANTIC_CONFIG_KWARGS = frozenset(
    {
        "allow_inf_nan",
        "arbitrary_types_allowed",
        "defer_build",
        "extra",
        "from_attributes",
        "frozen",
        "hide_input_in_errors",
        "ignored_types",
        "populate_by_name",
        "revalidate_instances",
        "serialize_by_alias",
        "str_strip_whitespace",
        "strict",
        "use_enum_values",
        "validate_assignment",
        "validate_by_alias",
        "validate_by_name",
        "validate_default",
    }
)
_MUTABLE_CONTAINERS = frozenset({"builtins.dict", "builtins.list", "builtins.set"})


def _is_module_getlogger(node: ast.expr, resolve: Callable[[ast.expr], str]) -> bool:
    return (
        isinstance(node, ast.Call)
        and resolve(node.func) == "logging.getLogger"
        and len(node.args) == 1
        and isinstance(node.args[0], ast.Name)
        and node.args[0].id == "__name__"
        and not node.keywords
    )


def _is_frozen_dataclass(
    node: ast.ClassDef, resolve: Callable[[ast.expr], str]
) -> bool:
    for decorator in node.decorator_list:
        if (
            isinstance(decorator, ast.Call)
            and resolve(decorator.func) == "dataclasses.dataclass"
            and any(
                kw.arg == "frozen"
                and isinstance(kw.value, ast.Constant)
                and kw.value.value is True
                for kw in decorator.keywords
            )
        ):
            return True
    return False


def _is_hidden_mutable_field(
    stmt: ast.stmt, resolve: Callable[[ast.expr], str]
) -> bool:
    if (
        not isinstance(stmt, ast.AnnAssign)
        or not isinstance(stmt.value, ast.Call)
        or resolve(stmt.value.func) != "dataclasses.field"
    ):
        return False
    has_init_false = any(
        kw.arg == "init"
        and isinstance(kw.value, ast.Constant)
        and kw.value.value is False
        for kw in stmt.value.keywords
    )
    has_mutable_factory = any(
        kw.arg == "default_factory" and resolve(kw.value) in _MUTABLE_CONTAINERS
        for kw in stmt.value.keywords
    )
    return has_init_false and has_mutable_factory


def _is_narrowing_assert(expr: ast.expr, resolve: Callable[[ast.expr], str]) -> bool:
    if isinstance(expr, ast.BoolOp) and isinstance(expr.op, ast.And):
        return all(_is_narrowing_assert(value, resolve) for value in expr.values)
    if isinstance(expr, ast.Compare):
        return bool(expr.ops) and all(
            isinstance(op, (ast.Is, ast.IsNot)) for op in expr.ops
        )
    if isinstance(expr, ast.Call):
        return (
            resolve(expr.func) == "builtins.isinstance"
            and len(expr.args) == 2
            and not expr.keywords
        )
    return False


def _enum_metadata(name: str) -> bool:
    sunder = (
        len(name) > 2
        and name[0] == name[-1] == "_"
        and name[1] != "_"
        and name[-2] != "_"
    )
    dunder = (
        len(name) > 4
        and name[:2] == name[-2:] == "__"
        and name[2] != "_"
        and name[-3] != "_"
    )
    private = name.startswith("__") and not name.endswith("__")
    return sunder or dunder or private


_TYPE_ALIAS_CONSTRUCTORS = frozenset(
    {
        "collections.abc.Callable",
        "typing.Annotated",
        "typing.Callable",
        "typing.Literal",
        "typing.Optional",
        "typing.Union",
        "typing_extensions.Annotated",
        "typing_extensions.Callable",
        "typing_extensions.Literal",
        "typing_extensions.Optional",
        "typing_extensions.Union",
    }
)


def _literal_str_choices(
    node: ast.expr, resolve: Callable[[ast.expr], str]
) -> tuple[str, ...] | None:
    if (
        isinstance(node, ast.Subscript)
        and resolve(node.value) in {"typing.Literal", "typing_extensions.Literal"}
        and isinstance(node.slice, ast.Tuple)
        and len(node.slice.elts) > 1
    ):
        values = [
            item.value
            for item in node.slice.elts
            if isinstance(item, ast.Constant) and isinstance(item.value, str)
        ]
        if len(values) == len(node.slice.elts) and len(set(values)) > 1:
            return tuple(sorted(set(values)))
    return None


def named_literal_aliases(
    source: str, *, module: str | None = None
) -> dict[tuple[str, ...], str]:
    """Return multi-string Literal value sets named by PEP 695 type aliases."""
    tree = ast.parse(source)
    scopes = Scopes(tree, module)
    resolve = scopes.resolve
    prefix = f"{module}." if module else ""
    found: dict[tuple[str, ...], str] = {}
    for stmt in tree.body:
        if isinstance(stmt, ast.TypeAlias):
            key = _literal_str_choices(stmt.value, resolve)
            if key is not None:
                found[key] = f"{prefix}{stmt.name.id}"
    return found


def check(
    source: str,
    *,
    module: str | None = None,
    known_literals: Mapping[tuple[str, ...], str] | None = None,
) -> list[Finding]:
    tree = ast.parse(source)
    scopes = Scopes(tree, module)
    resolve = scopes.resolve

    findings: list[Finding] = []

    def report(node: ast.stmt | ast.expr, code: str, message: str) -> None:
        findings.append(Finding(node.lineno, node.col_offset + 1, code, message))

    for imported in scopes.ambiguous:
        report(
            imported,
            "AL007",
            "Do not rebind imported type/sentinel names; use a distinct name.",
        )

    for stmt in tree.body:
        if isinstance(stmt, ast.If) and resolve(stmt.test) in {
            "typing.TYPE_CHECKING",
            "typing_extensions.TYPE_CHECKING",
        }:
            report(
                stmt,
                "AL020",
                "Use PEP 810 lazy imports instead of module-level "
                "if TYPE_CHECKING blocks.",
            )
        elif (
            isinstance(stmt, ast.AnnAssign)
            and stmt.value is not None
            and resolve(stmt.annotation)
            in {"typing.TypeAlias", "typing_extensions.TypeAlias"}
        ):
            report(
                stmt,
                "AL013",
                "Use PEP 695 `type Name = ...` syntax for module-level type aliases.",
            )
        elif (
            isinstance(stmt, ast.Assign)
            and len(stmt.targets) == 1
            and isinstance(stmt.targets[0], ast.Name)
            and isinstance(stmt.value, ast.Subscript)
            and resolve(stmt.value.value) in _TYPE_ALIAS_CONSTRUCTORS
        ):
            report(
                stmt,
                "AL013",
                "Use PEP 695 `type Name = ...` syntax for module-level type aliases.",
            )

    aliases = {
        id(node.value) for node in ast.walk(tree) if isinstance(node, ast.TypeAlias)
    }
    aliases.update(
        id(node.value)
        for node in ast.walk(tree)
        if isinstance(node, ast.AnnAssign)
        and node.value is not None
        and resolve(node.annotation)
        in {"typing.TypeAlias", "typing_extensions.TypeAlias"}
    )
    choices: dict[tuple[str, ...], list[ast.Subscript]] = defaultdict(list)
    for node in ast.walk(tree):
        alternatives: list[ast.expr] = []
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr):
            alternatives = [node.left, node.right]
        elif isinstance(node, ast.Subscript) and resolve(node.value) in {
            "typing.Union",
            "typing.Optional",
            "typing_extensions.Union",
            "typing_extensions.Optional",
        }:
            alternatives = (
                node.slice.elts if isinstance(node.slice, ast.Tuple) else [node.slice]
            )
        for alternative in alternatives:
            if resolve(alternative) in {"typing.Any", "typing_extensions.Any"}:
                report(
                    alternative,
                    "AL008",
                    "Any as a union alternative discards the value contract; "
                    "use object or the concrete type.",
                )
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and node.func.attr == "model_construct"
        ):
            report(
                node,
                "AL006",
                "Use a validated runtime model; model_construct bypasses validation.",
            )
        if isinstance(node, ast.Subscript):
            key = _literal_str_choices(node, resolve)
            if key is not None:
                choices[key].append(node)
    for key, occurrences in choices.items():
        if len(occurrences) > 1:
            for node in occurrences:
                if id(node) not in aliases:
                    report(
                        node,
                        "AL004",
                        "Name repeated Literal choices with a type alias; "
                        "reuse it where the choices have the same meaning.",
                    )
        elif known_literals and key in known_literals:
            for node in occurrences:
                if id(node) not in aliases:
                    report(
                        node,
                        "AL015",
                        f"Reuse existing named Literal alias "
                        f"{known_literals[key]} instead of duplicating the "
                        "choices inline.",
                    )

    sentinels: set[str] = set()
    valid_logger_calls: set[int] = set()
    for node in ast.walk(tree):
        if scopes.nodes.get(node) is scopes.root and isinstance(
            node, (ast.Assign, ast.AnnAssign, ast.NamedExpr)
        ):
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            value = node.value
            if (
                any(
                    isinstance(target, ast.Name) and target.id.isupper()
                    for target in targets
                )
                and isinstance(value, ast.Call)
                and resolve(value.func) == "builtins.object"
                and not value.args
                and not value.keywords
            ):
                report(
                    node,
                    "AL001",
                    "Use a typed sentinel instead of an object() constant.",
                )
            if isinstance(value, ast.Call) and resolve(value.func) in {
                "builtins.sentinel",
                "typing_extensions.sentinel",
            }:
                for target in targets:
                    if isinstance(target, ast.Name):
                        sentinels.add(target.id)
            if (
                isinstance(node, (ast.Assign, ast.AnnAssign))
                and value is not None
                and len(targets) == 1
                and isinstance(targets[0], ast.Name)
                and targets[0].id == "_LOGGER"
                and _is_module_getlogger(value, resolve)
            ):
                valid_logger_calls.add(id(value))

    for node in ast.walk(tree):
        if isinstance(node, ast.AnnAssign) and resolve(node.annotation) in {
            "typing.Any",
            "typing_extensions.Any",
        }:
            report(
                node.annotation,
                "AL011",
                "Avoid bare Any in variable annotations; use a concrete "
                "type or object.",
            )
        if isinstance(node, ast.Assert) and not _is_narrowing_assert(
            node.test, resolve
        ):
            report(
                node,
                "AL019",
                "Use production assert only for type/identity narrowing "
                "(is, is not, isinstance); raise an explicit error for "
                "runtime invariants.",
            )
        if (
            isinstance(node, ast.Call)
            and _is_module_getlogger(node, resolve)
            and id(node) not in valid_logger_calls
        ):
            report(
                node,
                "AL016",
                "Assign logging.getLogger(__name__) at module scope to _LOGGER.",
            )
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and node.func.attr == "model_copy"
        ):
            if any(
                _unpacked_update(keyword.value)
                if keyword.arg is None
                else keyword.arg == "update"
                and not (
                    isinstance(keyword.value, ast.Constant)
                    and keyword.value.value is None
                )
                for keyword in node.keywords
            ):
                report(
                    node,
                    "AL005",
                    "Model updates must pass validation; "
                    "model_copy(update=...) bypasses model invariants.",
                )
        elif (
            isinstance(node, ast.Call)
            and resolve(node.func) == "contextlib.suppress"
            and any(
                resolve(arg) in {"builtins.Exception", "builtins.BaseException"}
                for arg in node.args
            )
        ):
            report(
                node,
                "AL010",
                "Do not pass Exception or BaseException to "
                "contextlib.suppress(); catch specific exceptions or log "
                "the failure.",
            )
        elif isinstance(node, ast.Compare):
            operands = [node.left, *node.comparators]
            for left, operator, right in zip(
                operands[:-1], node.ops, operands[1:], strict=True
            ):
                if not isinstance(operator, (ast.Eq, ast.NotEq)):
                    continue
                if sentinels and any(
                    scopes.is_root_name(operand, sentinels) for operand in (left, right)
                ):
                    report(
                        node,
                        "AL014",
                        "Compare sentinel constants with is or is not, not equality.",
                    )
                    break
        elif isinstance(node, ast.ClassDef):
            if any(kw.arg in _PYDANTIC_CONFIG_KWARGS for kw in node.keywords):
                report(
                    node,
                    "AL012",
                    "Configure Pydantic models with "
                    "model_config = ConfigDict(...), not class keyword "
                    "arguments.",
                )
            if _is_frozen_dataclass(node, resolve):
                for stmt in node.body:
                    if _is_hidden_mutable_field(stmt, resolve):
                        report(
                            stmt,
                            "AL018",
                            "Do not put hidden mutable containers "
                            "(init=False, default_factory=set|list|dict) on "
                            "a frozen dataclass; use a plain class or "
                            "mutable dataclass.",
                        )
            if any(resolve(base) == "enum.StrEnum" for base in node.bases):
                members = [
                    member
                    for member in ast.walk(node)
                    if isinstance(member, (ast.Assign, ast.AnnAssign))
                    and scopes.nodes.get(member) is scopes.class_scopes[node]
                    and member.value is not None
                ]
                ignored: set[str] = set()
                for member in members:
                    targets = (
                        member.targets
                        if isinstance(member, ast.Assign)
                        else [member.target]
                    )
                    if not any(
                        isinstance(target, ast.Name) and target.id == "_ignore_"
                        for target in targets
                    ):
                        continue
                    value = member.value
                    if member not in node.body:
                        report(
                            member,
                            "AL003",
                            "Declare enum _ignore_ directly with literal names.",
                        )
                    elif isinstance(value, ast.Constant) and isinstance(
                        value.value, str
                    ):
                        ignored.update(value.value.split())
                    elif isinstance(value, (ast.List, ast.Tuple, ast.Set)) and all(
                        isinstance(item, ast.Constant) and isinstance(item.value, str)
                        for item in value.elts
                    ):
                        ignored.update(
                            item.value
                            for item in value.elts
                            if isinstance(item, ast.Constant)
                            and isinstance(item.value, str)
                        )
                    else:
                        report(
                            member,
                            "AL003",
                            "Declare enum _ignore_ with literal names.",
                        )
                for member in members:
                    targets = (
                        member.targets
                        if isinstance(member, ast.Assign)
                        else [member.target]
                    )
                    if all(
                        isinstance(target, ast.Name)
                        and (target.id in ignored or _enum_metadata(target.id))
                        for target in targets
                    ):
                        continue
                    if not (
                        isinstance(member.value, ast.Constant)
                        and isinstance(member.value.value, str)
                    ):
                        report(
                            member,
                            "AL003",
                            "Give StrEnum members explicit string values so "
                            "renaming a member cannot change stored/API "
                            "values.",
                        )
    findings = _apply_suppressions(source, findings)
    return sorted(findings, key=lambda finding: (finding.line, finding.column))


_STANDALONE_SCRIPTS = (
    Path("packages/albedo_file/priv/contained_read.py"),
    Path("scripts/api-reference.py"),
)


def source_paths() -> list[Path]:
    root = ROOT / "python"
    paths = [
        path
        for path in root.rglob("*.py")
        if ".venv" not in path.parts and "__pycache__" not in path.parts
    ]
    paths.extend(ROOT / relative for relative in _STANDALONE_SCRIPTS)
    return sorted(paths)


def _module_name(path: Path) -> str:
    python_root = ROOT / "python"
    relative = (
        path.relative_to(python_root)
        if path.is_relative_to(python_root)
        else path.relative_to(ROOT)
    )
    module = ".".join(relative.with_suffix("").parts)
    if module.endswith(".__init__"):
        module = module.removesuffix(".__init__")
    return module


def main() -> int:
    failed = False
    entries: list[tuple[Path, str, str]] = []
    known_literals: dict[tuple[str, ...], str] = {}
    for path in source_paths():
        module = _module_name(path)
        source = path.read_text(encoding="utf-8")
        try:
            for key, name in named_literal_aliases(source, module=module).items():
                known_literals.setdefault(key, name)
        except SyntaxError as error:
            print(f"{path.relative_to(ROOT)}:{error.lineno}: {error.msg}")
            failed = True
            continue
        entries.append((path, module, source))
    for path, module, source in entries:
        findings = check(source, module=module, known_literals=known_literals)
        for finding in findings:
            print(
                f"{path.relative_to(ROOT)}:{finding.line}:{finding.column}: "
                f"{finding.code} {finding.message}"
            )
            failed = True
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
