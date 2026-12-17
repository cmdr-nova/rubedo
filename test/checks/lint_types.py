"""Check Albedo's Python type, sentinel, and state conventions without imports."""

import ast
import io
import re
import sys
import tokenize
import warnings
from collections import defaultdict
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from checks.type_lint_scopes import Scopes

ROOT = Path(__file__).resolve().parents[2]
_NOQA_RE = re.compile(
    r"#\s*noqa\s*:\s*([A-Za-z0-9_]+(?:\s*,\s*[A-Za-z0-9_]+)*)",
    re.IGNORECASE,
)
_AL_CODE_RE = re.compile(r"^AL\d{3}$")
_REASON_REQUIRED_CODES = frozenset({"BLE001", "S110", "S112", "S603", "AL010", "AL027"})
_TEST_SLEEP_REASON_CODES = frozenset({"AL030"})
_TEST_SLEEP_TRACKED_CODES = frozenset({"AL028", "AL030"})
_NOQA_REASON_RE = re.compile(r"^\s+--\s+\S")


def _is_tracked_al_code(code: str, tracked_codes: frozenset[str] | None) -> bool:
    if tracked_codes is not None:
        return code in tracked_codes
    return _AL_CODE_RE.match(code) is not None


@dataclass(frozen=True)
class Finding:
    line: int
    column: int
    code: str
    message: str


def _parse_suppressions(
    source: str,
    *,
    reason_required: frozenset[str] = _REASON_REQUIRED_CODES,
    tracked_codes: frozenset[str] | None = None,
) -> tuple[dict[int, list[tuple[str, int]]], list[Finding]]:
    """Return ALxxx noqa directives by line and AL028 findings for missing reasons."""
    suppressions: dict[int, list[tuple[str, int]]] = defaultdict(list)
    missing_reasons: list[Finding] = []
    tokens = tokenize.generate_tokens(io.StringIO(source).readline)
    for token in tokens:
        if token.type != tokenize.COMMENT:
            continue
        match = _NOQA_RE.search(token.string)
        if match is None:
            continue
        codes = [raw.upper() for raw in re.split(r"[\s,]+", match.group(1).strip())]
        line = token.start[0]
        column = token.start[1] + match.start() + 1
        required = list(
            dict.fromkeys(code for code in codes if code in reason_required)
        )
        if required and _NOQA_REASON_RE.match(token.string[match.end() :]) is None:
            missing_reasons.append(
                Finding(
                    line,
                    column,
                    "AL028",
                    f"Explain why {', '.join(required)} is suppressed "
                    "with '-- <reason>'.",
                )
            )
        for code in codes:
            if _is_tracked_al_code(code, tracked_codes):
                suppressions[line].append((code, column))
    return suppressions, missing_reasons


def _apply_suppressions(
    source: str,
    findings: list[Finding],
    *,
    reason_required: frozenset[str] = _REASON_REQUIRED_CODES,
    tracked_codes: frozenset[str] | None = None,
) -> list[Finding]:
    suppressions, missing_reasons = _parse_suppressions(
        source,
        reason_required=reason_required,
        tracked_codes=tracked_codes,
    )
    if not suppressions:
        return [*findings, *missing_reasons]
    used: set[tuple[int, str]] = set()
    kept: list[Finding] = []
    for finding in findings:
        line_codes = {
            code for code, _ in suppressions.get(finding.line, ()) if code != "AL028"
        }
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
    kept.extend(missing_reasons)
    return kept


def _unpacked_update(value: ast.expr) -> bool:
    if not isinstance(value, ast.Dict):
        return True
    for key, item in zip(value.keys, value.values, strict=True):
        if key is None:
            if _unpacked_update(item):
                return True
        elif (
            not isinstance(key, ast.Constant)
            or not isinstance(key.value, str)
            or (
                key.value == "update"
                and not (isinstance(item, ast.Constant) and item.value is None)
            )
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


_CALLABLE_NAMES = frozenset(
    {
        "collections.abc.Callable",
        "typing.Callable",
        "typing_extensions.Callable",
    }
)
_OBJECT_MAPPING_NAMES = frozenset(
    {
        "builtins.dict",
        "builtins.frozendict",
        "typing.Dict",
        "collections.abc.Mapping",
        "typing.Mapping",
        "collections.abc.MutableMapping",
        "typing.MutableMapping",
    }
)
_PYDANTIC_MODEL_BASES = frozenset(
    {"pydantic.BaseModel", "pydantic_settings.BaseSettings"}
)

type _Resolver = Callable[[ast.expr], str]
type _Reporter = Callable[[ast.stmt | ast.expr, str, str], None]


def _literal_str_choices(node: ast.expr, resolve: _Resolver) -> tuple[str, ...] | None:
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


def _assignment_targets(stmt: ast.Assign | ast.AnnAssign) -> list[ast.expr]:
    return stmt.targets if isinstance(stmt, ast.Assign) else [stmt.target]


def _extract_ignore_literals(value: ast.expr | None) -> set[str] | None:
    if isinstance(value, ast.Constant) and isinstance(value.value, str):
        return set(value.value.split())
    if isinstance(value, (ast.List, ast.Tuple, ast.Set)) and all(
        isinstance(item, ast.Constant) and isinstance(item.value, str)
        for item in value.elts
    ):
        return {
            item.value
            for item in value.elts
            if isinstance(item, ast.Constant) and isinstance(item.value, str)
        }
    return None


def _has_ignore_target(targets: Sequence[ast.expr]) -> bool:
    return any(isinstance(t, ast.Name) and t.id == "_ignore_" for t in targets)


def _is_ignored_enum_targets(targets: Sequence[ast.expr], ignored: set[str]) -> bool:
    return all(
        isinstance(t, ast.Name) and (t.id in ignored or _enum_metadata(t.id))
        for t in targets
    )


def _collect_enum_ignored(body: Sequence[ast.stmt]) -> set[str]:
    ignored: set[str] = set()
    for stmt in body:
        if not isinstance(stmt, (ast.Assign, ast.AnnAssign)):
            continue
        if not _has_ignore_target(_assignment_targets(stmt)):
            continue
        value = stmt.value
        if isinstance(value, ast.Constant) and isinstance(value.value, str):
            ignored.update(value.value.split())
        elif isinstance(value, (ast.List, ast.Tuple, ast.Set)):
            ignored.update(
                item.value
                for item in value.elts
                if isinstance(item, ast.Constant) and isinstance(item.value, str)
            )
    return ignored


def _str_enum_choices(node: ast.ClassDef, resolve: _Resolver) -> tuple[str, ...] | None:
    if not any(resolve(base) == "enum.StrEnum" for base in node.bases):
        return None
    ignored = _collect_enum_ignored(node.body)
    values: list[str] = []
    for stmt in node.body:
        if not isinstance(stmt, (ast.Assign, ast.AnnAssign)) or stmt.value is None:
            continue
        if _is_ignored_enum_targets(_assignment_targets(stmt), ignored):
            continue
        if not (
            isinstance(stmt.value, ast.Constant) and isinstance(stmt.value.value, str)
        ):
            return None
        values.append(stmt.value.value)
    unique = sorted(set(values))
    return tuple(unique) if len(unique) > 1 else None


def named_literal_aliases(
    source: str, *, module: str | None = None
) -> dict[tuple[str, ...], str]:
    """Return multi-string value sets named by Literal aliases or StrEnums."""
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
        elif isinstance(stmt, ast.ClassDef):
            key = _str_enum_choices(stmt, resolve)
            if key is not None:
                found.setdefault(key, f"{prefix}{stmt.name}")
    return found


def _is_dataclass(node: ast.ClassDef, resolve: _Resolver) -> bool:
    return any(
        resolve(decorator) == "dataclasses.dataclass"
        or (
            isinstance(decorator, ast.Call)
            and resolve(decorator.func) == "dataclasses.dataclass"
        )
        for decorator in node.decorator_list
    )


def _has_model_config(node: ast.ClassDef) -> bool:
    for stmt in node.body:
        if isinstance(stmt, ast.Assign) and any(
            isinstance(t, ast.Name) and t.id == "model_config" for t in stmt.targets
        ):
            return True
        if (
            isinstance(stmt, ast.AnnAssign)
            and isinstance(stmt.target, ast.Name)
            and stmt.target.id == "model_config"
        ):
            return True
    return False


def _is_object_mapping(node: ast.expr, resolve: _Resolver) -> bool:
    return (
        isinstance(node, ast.Subscript)
        and resolve(node.value) in _OBJECT_MAPPING_NAMES
        and isinstance(node.slice, ast.Tuple)
        and len(node.slice.elts) == 2
        and resolve(node.slice.elts[0]) == "builtins.str"
        and resolve(node.slice.elts[1]) == "builtins.object"
    )


def _check_module_statements(
    tree: ast.Module, resolve: _Resolver, report: _Reporter
) -> None:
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
        elif _is_type_alias(stmt, resolve):
            report(
                stmt,
                "AL013",
                "Use PEP 695 `type Name = ...` syntax for module-level type aliases.",
            )


def _is_type_alias(stmt: ast.stmt, resolve: _Resolver) -> bool:
    match stmt:
        case ast.AnnAssign(annotation=annotation, value=ast.expr()):
            return resolve(annotation) in {
                "typing.TypeAlias",
                "typing_extensions.TypeAlias",
            }
        case ast.Assign(targets=[ast.Name()], value=ast.Subscript(value=constructor)):
            return resolve(constructor) in _TYPE_ALIAS_CONSTRUCTORS
        case _:
            return False


_ANY_NAMES = frozenset({"typing.Any", "typing_extensions.Any"})
_UNION_SUBSCRIPT_NAMES = frozenset(
    {
        "typing.Union",
        "typing.Optional",
        "typing_extensions.Union",
        "typing_extensions.Optional",
    }
)


def _function_annotations(
    node: ast.FunctionDef | ast.AsyncFunctionDef,
) -> list[ast.expr]:
    args = [
        *node.args.posonlyargs,
        *node.args.args,
        *node.args.kwonlyargs,
        node.args.vararg,
        node.args.kwarg,
    ]
    annotations = [
        arg.annotation for arg in args if arg is not None and arg.annotation is not None
    ]
    if node.returns is not None:
        annotations.append(node.returns)
    return annotations


def _iter_annotations(tree: ast.Module) -> list[ast.expr]:
    annotations: list[ast.expr] = []
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            annotations.extend(_function_annotations(node))
        elif isinstance(node, ast.AnnAssign):
            annotations.append(node.annotation)
        elif isinstance(node, ast.TypeAlias):
            annotations.append(node.value)
    return annotations


def _check_nested_any(
    tree: ast.Module,
    resolve: _Resolver,
    report: _Reporter,
    excluded: set[int],
) -> None:
    reported: set[int] = set(excluded)
    for annotation in _iter_annotations(tree):
        for sub in ast.walk(annotation):
            if (
                not isinstance(sub, ast.Subscript)
                or resolve(sub.value) in _UNION_SUBSCRIPT_NAMES
            ):
                continue
            for inner in ast.walk(sub.slice):
                if (
                    isinstance(inner, (ast.Name, ast.Attribute))
                    and id(inner) not in reported
                    and resolve(inner) in _ANY_NAMES
                ):
                    reported.add(id(inner))
                    report(
                        inner,
                        "AL021",
                        "Avoid nested Any in production annotations; use a "
                        "concrete type, object, or TypeVar, or document the "
                        "boundary with # noqa: AL021.",
                    )


def _collect_alias_ids(tree: ast.Module, resolve: _Resolver) -> set[int]:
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
    return aliases


def _report_unaliased_literals(
    occurrences: Sequence[ast.Subscript],
    aliases: set[int],
    code: str,
    message: str,
    report: _Reporter,
) -> None:
    for node in occurrences:
        if id(node) not in aliases:
            report(node, code, message)


def _report_literal_choices(
    choices: dict[tuple[str, ...], list[ast.Subscript]],
    aliases: set[int],
    known_literals: Mapping[tuple[str, ...], str] | None,
    report: _Reporter,
) -> None:
    for key, occurrences in choices.items():
        if len(occurrences) > 1:
            _report_unaliased_literals(
                occurrences,
                aliases,
                "AL004",
                "Name repeated Literal choices with a type alias; "
                "reuse it where the choices have the same meaning.",
                report,
            )
        elif known_literals and key in known_literals:
            _report_unaliased_literals(
                occurrences,
                aliases,
                "AL015",
                f"Reuse existing named Literal alias {known_literals[key]} "
                "instead of duplicating the choices inline.",
                report,
            )


def _union_alternatives(node: ast.AST, resolve: _Resolver) -> list[ast.expr]:
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr):
        return [node.left, node.right]
    if (
        isinstance(node, ast.Subscript)
        and resolve(node.value) in _UNION_SUBSCRIPT_NAMES
    ):
        return node.slice.elts if isinstance(node.slice, ast.Tuple) else [node.slice]
    return []


def _is_ellipsis_callable(node: ast.Subscript, resolve: _Resolver) -> bool:
    return (
        resolve(node.value) in _CALLABLE_NAMES
        and isinstance(node.slice, ast.Tuple)
        and len(node.slice.elts) == 2
        and isinstance(node.slice.elts[0], ast.Constant)
        and node.slice.elts[0].value is Ellipsis
    )


def _check_subscript_node(
    node: ast.Subscript,
    resolve: _Resolver,
    choices: dict[tuple[str, ...], list[ast.Subscript]],
    report: _Reporter,
) -> None:
    if _is_ellipsis_callable(node, resolve):
        report(
            node,
            "AL022",
            "Use an explicit parameter list or Protocol instead of Callable[..., ...].",
        )
    key = _literal_str_choices(node, resolve)
    if key is not None:
        choices[key].append(node)


def _check_unions_and_literals(
    tree: ast.Module,
    resolve: _Resolver,
    report: _Reporter,
    known_literals: Mapping[tuple[str, ...], str] | None,
) -> None:
    aliases = _collect_alias_ids(tree, resolve)
    direct_union_any: set[int] = set()
    choices: dict[tuple[str, ...], list[ast.Subscript]] = defaultdict(list)
    for node in ast.walk(tree):
        for alternative in _union_alternatives(node, resolve):
            if resolve(alternative) in _ANY_NAMES:
                direct_union_any.add(id(alternative))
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
            _check_subscript_node(node, resolve, choices, report)
    _check_nested_any(tree, resolve, report, direct_union_any)
    _report_literal_choices(choices, aliases, known_literals, report)


def _is_object_constant(
    targets: Sequence[ast.expr], value: ast.expr | None, resolve: _Resolver
) -> bool:
    return (
        any(isinstance(target, ast.Name) and target.id.isupper() for target in targets)
        and isinstance(value, ast.Call)
        and resolve(value.func) == "builtins.object"
        and not value.args
        and not value.keywords
    )


def _is_sentinel_declaration(value: ast.expr | None, resolve: _Resolver) -> bool:
    return isinstance(value, ast.Call) and resolve(value.func) in {
        "builtins.sentinel",
        "typing_extensions.sentinel",
    }


def _collect_root_declarations(
    tree: ast.Module,
    scopes: Scopes,
    resolve: _Resolver,
    report: _Reporter,
) -> tuple[set[str], set[int]]:
    sentinels: set[str] = set()
    valid_logger_calls: set[int] = set()
    for node in ast.walk(tree):
        if scopes.nodes.get(node) is not scopes.root or not isinstance(
            node, (ast.Assign, ast.AnnAssign, ast.NamedExpr)
        ):
            continue
        targets = node.targets if isinstance(node, ast.Assign) else [node.target]
        value = node.value
        if _is_object_constant(targets, value, resolve):
            report(
                node,
                "AL001",
                "Use a typed sentinel instead of an object() constant.",
            )
        if _is_sentinel_declaration(value, resolve):
            sentinels.update(
                target.id for target in targets if isinstance(target, ast.Name)
            )
        match node:
            case (
                ast.Assign(targets=[ast.Name(id="_LOGGER")])
                | ast.AnnAssign(target=ast.Name(id="_LOGGER"))
            ) if value is not None and _is_module_getlogger(value, resolve):
                valid_logger_calls.add(id(value))
    return sentinels, valid_logger_calls


def _check_call_node(
    node: ast.Call,
    resolve: _Resolver,
    valid_logger_calls: set[int],
    report: _Reporter,
) -> None:
    if _is_module_getlogger(node, resolve) and id(node) not in valid_logger_calls:
        report(
            node,
            "AL016",
            "Assign logging.getLogger(__name__) at module scope to _LOGGER.",
        )
    if (
        isinstance(node.func, ast.Attribute)
        and node.func.attr == "model_copy"
        and any(
            _unpacked_update(keyword.value)
            if keyword.arg is None
            else keyword.arg == "update"
            and not (
                isinstance(keyword.value, ast.Constant) and keyword.value.value is None
            )
            for keyword in node.keywords
        )
    ):
        report(
            node,
            "AL005",
            "Model updates must pass validation; "
            "model_copy(update=...) bypasses model invariants.",
        )
    elif resolve(node.func) == "contextlib.suppress" and any(
        resolve(arg) in {"builtins.Exception", "builtins.BaseException"}
        for arg in node.args
    ):
        report(
            node,
            "AL010",
            "Do not pass Exception or BaseException to "
            "contextlib.suppress(); catch specific exceptions or log "
            "the failure.",
        )
    elif (
        isinstance(node.func, ast.Attribute)
        and node.func.attr == "model_validate"
        and any(
            isinstance(sub, ast.Call)
            and isinstance(sub.func, ast.Attribute)
            and sub.func.attr == "model_dump"
            for arg in (*node.args, *(kw.value for kw in node.keywords))
            for sub in ast.walk(arg)
        )
    ):
        report(
            node,
            "AL025",
            "Avoid rebuilding models via model_validate(model_dump()); "
            "pass explicit keyword arguments instead.",
        )
    elif resolve(node.func) in {"typing.cast", "typing_extensions.cast"}:
        report(
            node,
            "AL027",
            "Avoid unchecked typing.cast() in production code; narrow the "
            "type directly or document the boundary with # noqa: AL027.",
        )
    elif any(
        kw.arg is None
        and isinstance(kw.value, ast.Call)
        and resolve(kw.value.func) == "builtins.dict"
        for kw in node.keywords
    ):
        report(
            node,
            "AL025",
            "Avoid unpacking **dict(...) into calls; pass explicit "
            "keyword arguments instead.",
        )


def _collect_str_enum_ignored(
    node: ast.ClassDef,
    members: Sequence[ast.Assign | ast.AnnAssign],
    report: _Reporter,
) -> set[str]:
    ignored: set[str] = set()
    for member in members:
        if not _has_ignore_target(_assignment_targets(member)):
            continue
        if member not in node.body:
            report(
                member,
                "AL003",
                "Declare enum _ignore_ directly with literal names.",
            )
            continue
        names = _extract_ignore_literals(member.value)
        if names is None:
            report(
                member,
                "AL003",
                "Declare enum _ignore_ with literal names.",
            )
        else:
            ignored.update(names)
    return ignored


def _check_str_enum_class(
    node: ast.ClassDef, scopes: Scopes, report: _Reporter
) -> None:
    members = [
        member
        for member in ast.walk(node)
        if isinstance(member, (ast.Assign, ast.AnnAssign))
        and scopes.nodes.get(member) is scopes.class_scopes[node]
        and member.value is not None
    ]
    ignored = _collect_str_enum_ignored(node, members, report)
    for member in members:
        if _is_ignored_enum_targets(_assignment_targets(member), ignored):
            continue
        if not (
            isinstance(member.value, ast.Constant)
            and isinstance(member.value.value, str)
        ):
            report(
                member,
                "AL003",
                "Give StrEnum members explicit string values so "
                "renaming a member cannot change stored/API values.",
            )


def _check_frozen_dataclass_fields(
    node: ast.ClassDef, resolve: _Resolver, report: _Reporter
) -> None:
    for stmt in node.body:
        if _is_hidden_mutable_field(stmt, resolve):
            report(
                stmt,
                "AL018",
                "Do not put hidden mutable containers "
                "(init=False, default_factory=set|list|dict) on "
                "a frozen dataclass; use a plain class or mutable dataclass.",
            )


def _check_model_field_mappings(
    node: ast.ClassDef, resolve: _Resolver, report: _Reporter
) -> None:
    for stmt in node.body:
        if not isinstance(stmt, ast.AnnAssign):
            continue
        for sub in ast.walk(stmt.annotation):
            if isinstance(sub, ast.Subscript) and _is_object_mapping(sub, resolve):
                report(
                    sub,
                    "AL026",
                    "Avoid untyped [str, object] mappings on model or "
                    "dataclass fields; narrow to JsonValue, a TypedDict, "
                    "or a model.",
                )


def _is_model_or_dataclass(node: ast.ClassDef, resolve: _Resolver) -> bool:
    return (
        _is_dataclass(node, resolve)
        or _has_model_config(node)
        or any(resolve(base) in _PYDANTIC_MODEL_BASES for base in node.bases)
    )


def _check_class_node(
    node: ast.ClassDef,
    scopes: Scopes,
    resolve: _Resolver,
    report: _Reporter,
) -> None:
    if any(kw.arg in _PYDANTIC_CONFIG_KWARGS for kw in node.keywords):
        report(
            node,
            "AL012",
            "Configure Pydantic models with "
            "model_config = ConfigDict(...), not class keyword arguments.",
        )
    if _is_frozen_dataclass(node, resolve):
        _check_frozen_dataclass_fields(node, resolve, report)
    if _is_model_or_dataclass(node, resolve):
        _check_model_field_mappings(node, resolve, report)
    if any(resolve(base) == "enum.StrEnum" for base in node.bases):
        _check_str_enum_class(node, scopes, report)


def _check_sentinel_compare(
    node: ast.Compare,
    scopes: Scopes,
    sentinels: set[str],
    report: _Reporter,
) -> None:
    if not sentinels:
        return
    operands = [node.left, *node.comparators]
    for left, operator, right in zip(
        operands[:-1], node.ops, operands[1:], strict=True
    ):
        if isinstance(operator, (ast.Eq, ast.NotEq)) and any(
            scopes.is_root_name(operand, sentinels) for operand in (left, right)
        ):
            report(
                node,
                "AL014",
                "Compare sentinel constants with is or is not, not equality.",
            )
            return


def _check_walked_node(
    node: ast.AST,
    scopes: Scopes,
    resolve: _Resolver,
    sentinels: set[str],
    valid_logger_calls: set[int],
    report: _Reporter,
) -> None:
    if isinstance(node, ast.AnnAssign) and resolve(node.annotation) in _ANY_NAMES:
        report(
            node.annotation,
            "AL011",
            "Avoid bare Any in variable annotations; use a concrete type or object.",
        )
    elif isinstance(node, ast.Assert) and not _is_narrowing_assert(node.test, resolve):
        report(
            node,
            "AL019",
            "Use production assert only for type/identity narrowing "
            "(is, is not, isinstance); raise an explicit error for "
            "runtime invariants.",
        )
    elif isinstance(node, ast.Call):
        _check_call_node(node, resolve, valid_logger_calls, report)
    elif isinstance(node, ast.Compare):
        _check_sentinel_compare(node, scopes, sentinels, report)
    elif isinstance(node, ast.ClassDef):
        _check_class_node(node, scopes, resolve, report)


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

    _check_module_statements(tree, resolve, report)
    _check_unions_and_literals(tree, resolve, report, known_literals)
    sentinels, valid_logger_calls = _collect_root_declarations(
        tree, scopes, resolve, report
    )

    for node in ast.walk(tree):
        _check_walked_node(node, scopes, resolve, sentinels, valid_logger_calls, report)
    findings = _apply_suppressions(source, findings)
    return sorted(findings, key=lambda finding: (finding.line, finding.column))


_STANDALONE_SCRIPTS = (
    Path("packages/albedo_file/priv/contained_read.py"),
    Path("scripts/api-reference.py"),
)
_TEST_POLICY_ROOTS = (Path("test"), Path("e2e"), Path("perf"))
_EXCLUDED_DIRS = frozenset({".venv", "__pycache__", "build", "dist"})
_PYTEST_FIXTURE_NAMES = frozenset(
    {
        "pytest.fixture",
        "pytest.yield_fixture",
        "_pytest.fixtures.fixture",
        "_pytest.fixtures.yield_fixture",
    }
)
_PYTEST_FIXTURE_MODULES = frozenset({"pytest", "_pytest.fixtures"})
_PYTEST_FIXTURE_ATTRS = frozenset({"fixture", "yield_fixture"})


def _is_sleep_policy_path(path: Path, *, root: Path = ROOT) -> bool:
    parts = path.relative_to(root).parts
    return (
        parts[:1] == ("e2e",)
        or parts[:2] == ("test", "harness")
        or (len(parts) >= 3 and parts[0] == "extensions" and parts[2] == "e2e")
    )


def _check_test_policy_call(
    node: ast.Call,
    resolve: _Resolver,
    report: _Reporter,
    *,
    check_sleep: bool,
) -> None:
    target = resolve(node.func)
    if target in _PYTEST_FIXTURE_NAMES:
        report(
            node,
            "AL029",
            "Do not define pytest fixtures; keep test setup in explicit "
            "context managers or *_support.py helpers.",
        )
    elif check_sleep and target == "time.sleep":
        report(
            node,
            "AL030",
            "Wait on events or conditions instead of time.sleep() in tests, "
            "or explain an intentional polling/pacing sleep with "
            "# noqa: AL030 -- <reason>.",
        )


def _check_test_policy_node(
    node: ast.AST,
    resolve: _Resolver,
    report: _Reporter,
    *,
    check_sleep: bool,
) -> None:
    if (
        isinstance(node, ast.ImportFrom)
        and node.level == 0
        and node.module in _PYTEST_FIXTURE_MODULES
        and any(alias.name in _PYTEST_FIXTURE_ATTRS for alias in node.names)
    ):
        report(
            node,
            "AL029",
            "Do not import pytest.fixture; keep test setup in explicit "
            "context managers or *_support.py helpers.",
        )
    elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
        for decorator in node.decorator_list:
            if (
                not isinstance(decorator, ast.Call)
                and resolve(decorator) in _PYTEST_FIXTURE_NAMES
            ):
                report(
                    decorator,
                    "AL029",
                    "Do not define pytest fixtures; keep test setup in explicit "
                    "context managers or *_support.py helpers.",
                )
    elif isinstance(node, ast.Call):
        _check_test_policy_call(node, resolve, report, check_sleep=check_sleep)


def check_test_policy(
    source: str,
    *,
    path: Path | None = None,
    module: str | None = None,
    check_sleep: bool = True,
) -> list[Finding]:
    """Check repository test-suite conventions without production typing rules."""
    findings: list[Finding] = []
    if path is not None and path.name == "conftest.py":
        findings.append(
            Finding(
                1,
                1,
                "AL029",
                "Do not add conftest.py; keep test setup in explicit context "
                "managers or *_support.py helpers.",
            )
        )
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", SyntaxWarning)
        tree = ast.parse(
            source, filename=str(path) if path is not None else "<unknown>"
        )
    scopes = Scopes(tree, module)

    def report(node: ast.stmt | ast.expr, code: str, message: str) -> None:
        findings.append(Finding(node.lineno, node.col_offset + 1, code, message))

    for node in ast.walk(tree):
        _check_test_policy_node(node, scopes.resolve, report, check_sleep=check_sleep)
    if check_sleep:
        findings = _apply_suppressions(
            source,
            findings,
            reason_required=_TEST_SLEEP_REASON_CODES,
            tracked_codes=_TEST_SLEEP_TRACKED_CODES,
        )
    return sorted(findings, key=lambda finding: (finding.line, finding.column))


def source_paths() -> list[Path]:
    root = ROOT / "python"
    paths = [
        path
        for path in root.rglob("*.py")
        if ".venv" not in path.parts and "__pycache__" not in path.parts
    ]
    paths.extend(ROOT / relative for relative in _STANDALONE_SCRIPTS)
    return sorted(paths)


def test_policy_paths(root: Path = ROOT) -> list[Path]:
    roots = [root / relative for relative in _TEST_POLICY_ROOTS]
    extensions = root / "extensions"
    if extensions.is_dir():
        roots.extend(sorted(extensions.glob("*/e2e")))
    paths: list[Path] = []
    for directory in roots:
        if not directory.is_dir():
            continue
        paths.extend(
            path
            for path in directory.rglob("*.py")
            if not (_EXCLUDED_DIRS & set(path.relative_to(root).parts))
        )
    return sorted(set(paths))


def _module_name(path: Path, *, root: Path = ROOT) -> str:
    python_root = root / "python"
    relative = (
        path.relative_to(python_root)
        if path.is_relative_to(python_root)
        else path.relative_to(root)
    )
    module = ".".join(relative.with_suffix("").parts)
    if module.endswith(".__init__"):
        module = module.removesuffix(".__init__")
    return module


def _check_test_policy_files(root: Path = ROOT) -> bool:
    failed = False
    for path in test_policy_paths(root):
        source = path.read_text(encoding="utf-8")
        try:
            findings = check_test_policy(
                source,
                path=path,
                module=_module_name(path, root=root),
                check_sleep=_is_sleep_policy_path(path, root=root),
            )
        except SyntaxError as error:
            print(f"{path.relative_to(root)}:{error.lineno}: {error.msg}")
            failed = True
            continue
        for finding in findings:
            print(
                f"{path.relative_to(root)}:{finding.line}:{finding.column}: "
                f"{finding.code} {finding.message}"
            )
            failed = True
    return failed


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
    if _check_test_policy_files():
        failed = True
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
