"""Lexical import resolution for syntax lints, without importing checked code.

Bindings are conservative within a scope: reassignment makes an imported
name unknown. Function bodies skip class namespaces, while defaults and
decorators use the defining scope. This does not infer runtime alias values.
"""

import ast
from dataclasses import dataclass, field
from typing import override

CHECKED_IMPORTS = {
    "enum",
    "enum.StrEnum",
    "typing",
    "typing.Annotated",
    "typing.Callable",
    "typing.Dict",
    "typing.Literal",
    "typing.Mapping",
    "typing.MutableMapping",
    "typing.Any",
    "typing.Optional",
    "typing.TYPE_CHECKING",
    "typing.TypeAlias",
    "typing.Union",
    "typing.cast",
    "typing_extensions",
    "typing_extensions.Annotated",
    "typing_extensions.Callable",
    "typing_extensions.Literal",
    "typing_extensions.Any",
    "typing_extensions.Optional",
    "typing_extensions.TYPE_CHECKING",
    "typing_extensions.TypeAlias",
    "typing_extensions.Union",
    "typing_extensions.cast",
    "typing_extensions.sentinel",
    "collections.abc",
    "collections.abc.Callable",
    "collections.abc.Mapping",
    "collections.abc.MutableMapping",
    "builtins",
    "builtins.object",
    "builtins.Exception",
    "builtins.BaseException",
    "builtins.sentinel",
    "builtins.isinstance",
    "builtins.set",
    "builtins.list",
    "builtins.dict",
    "builtins.frozendict",
    "builtins.str",
    "contextlib",
    "contextlib.suppress",
    "dataclasses",
    "dataclasses.dataclass",
    "dataclasses.field",
    "logging",
    "logging.getLogger",
    "pydantic",
    "pydantic.BaseModel",
    "pydantic_settings",
    "pydantic_settings.BaseSettings",
}


class _Bindings(ast.NodeVisitor):
    def __init__(self, module: str | None, *, annotations_bind: bool = False) -> None:
        self.module = module
        self.annotations_bind = annotations_bind
        self.names: dict[str, str | None] = {}
        self.assigned: set[str] = set()
        self.globals: set[str] = set()
        self.nonlocals: set[str] = set()
        self.imports: list[tuple[str, str, ast.Import | ast.ImportFrom]] = []

    def bind(self, name: str, value: str | None = None) -> None:
        if value is None or (name in self.names and self.names[name] != value):
            self.assigned.add(name)
        self.names[name] = None if name in self.assigned else value

    @override
    def visit_Name(self, node: ast.Name) -> None:
        if isinstance(node.ctx, (ast.Store, ast.Del)):
            self.bind(node.id)

    @override
    def visit_AnnAssign(self, node: ast.AnnAssign) -> None:
        if node.value is None and not self.annotations_bind:
            self.visit(node.annotation)
        else:
            self.generic_visit(node)

    @override
    def visit_Import(self, node: ast.Import) -> None:
        for alias in node.names:
            self.imports.append(
                (alias.asname or alias.name.split(".")[0], alias.name, node)
            )
            self.bind(
                alias.asname or alias.name.split(".")[0],
                alias.name if alias.asname else alias.name.split(".")[0],
            )

    @override
    def visit_ImportFrom(self, node: ast.ImportFrom) -> None:
        module = node.module or ""
        if node.level:
            if self.module is None:
                return
            parents = self.module.split(".")[: -node.level]
            module = ".".join([*parents, module]).rstrip(".")
        for alias in node.names:
            self.imports.append(
                (alias.asname or alias.name, f"{module}.{alias.name}", node)
            )
            self.bind(alias.asname or alias.name, f"{module}.{alias.name}")

    @override
    def visit_Global(self, node: ast.Global) -> None:
        self.globals.update(node.names)

    @override
    def visit_Nonlocal(self, node: ast.Nonlocal) -> None:
        self.nonlocals.update(node.names)

    @override
    def visit_FunctionDef(self, node: ast.FunctionDef | ast.AsyncFunctionDef) -> None:
        self.bind(node.name)
        for value in [
            *node.decorator_list,
            *node.args.defaults,
            *node.args.kw_defaults,
        ]:
            if value is not None:
                self.visit(value)

    visit_AsyncFunctionDef = visit_FunctionDef

    @override
    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        self.bind(node.name)
        for value in [*node.decorator_list, *node.bases, *node.keywords]:
            self.visit(value)

    @override
    def visit_Lambda(self, node: ast.Lambda) -> None:
        for value in [*node.args.defaults, *node.args.kw_defaults]:
            if value is not None:
                self.visit(value)

    @override
    def visit_comprehension(self, node: ast.comprehension) -> None:
        # Iteration targets are local; walrus assignments in expressions
        # belong to the enclosing scope and still need to be collected.
        self.visit(node.iter)
        for condition in node.ifs:
            self.visit(condition)

    @override
    def visit_ExceptHandler(self, node: ast.ExceptHandler) -> None:
        if node.name:
            self.bind(node.name)
        self.generic_visit(node)

    @override
    def visit_MatchAs(self, node: ast.MatchAs) -> None:
        if node.name:
            self.bind(node.name)
        self.generic_visit(node)

    @override
    def visit_MatchStar(self, node: ast.MatchStar) -> None:
        if node.name:
            self.bind(node.name)

    @override
    def visit_MatchMapping(self, node: ast.MatchMapping) -> None:
        if node.rest:
            self.bind(node.rest)
        self.generic_visit(node)


@dataclass
class _Scope:
    parent: _Scope | None
    bindings: _Bindings
    is_class: bool = False
    type_parameters: set[str] = field(default_factory=set)

    def lookup(self, name: str) -> str:
        if name in self.bindings.names:
            return self.bindings.names[name] or ""
        if name in self.bindings.globals and self.parent is not None:
            scope = self.parent
            while scope.parent is not None:
                scope = scope.parent
            return scope.lookup(name)
        return self.parent.lookup(name) if self.parent else ""

    def closure(self) -> _Scope:
        if not self.is_class or self.parent is None:
            return self
        parent = self.parent.closure()
        if not self.type_parameters:
            return parent
        parameters = _Bindings(self.bindings.module)
        for name in self.type_parameters:
            parameters.bind(name)
        return _Scope(parent, parameters)


class Scopes(ast.NodeVisitor):
    """Resolve an expression using the scope in which Python evaluates it."""

    def __init__(self, tree: ast.Module, module: str | None = None) -> None:
        self.module = module
        self.nodes: dict[ast.AST, _Scope] = {}
        self.ambiguous: list[ast.Import | ast.ImportFrom] = []
        self.all_scopes: list[_Scope] = []
        self.class_scopes: dict[ast.ClassDef, _Scope] = {}
        self.scope = self.make_scope(tree.body, None)
        self.root = self.scope
        self.scope.bindings.names.setdefault("object", "builtins.object")
        self.scope.bindings.names.setdefault("Exception", "builtins.Exception")
        self.scope.bindings.names.setdefault("BaseException", "builtins.BaseException")
        self.scope.bindings.names.setdefault("sentinel", "builtins.sentinel")
        self.scope.bindings.names.setdefault("isinstance", "builtins.isinstance")
        self.scope.bindings.names.setdefault("set", "builtins.set")
        self.scope.bindings.names.setdefault("list", "builtins.list")
        self.scope.bindings.names.setdefault("dict", "builtins.dict")
        self.scope.bindings.names.setdefault("frozendict", "builtins.frozendict")
        self.scope.bindings.names.setdefault("str", "builtins.str")
        self.visit(tree)
        self.invalidate_nonlocal_writes()
        self.ambiguous = list(dict.fromkeys(self.ambiguous))

    def make_scope(
        self,
        body: list[ast.stmt],
        parent: _Scope | None,
        args: ast.arguments | None = None,
        *,
        is_class: bool = False,
    ) -> _Scope:
        bindings = _Bindings(self.module, annotations_bind=args is not None)
        for node in body:
            bindings.visit(node)
        if args is not None:
            for arg in [
                *args.posonlyargs,
                *args.args,
                *args.kwonlyargs,
                args.vararg,
                args.kwarg,
            ]:
                if arg is not None:
                    bindings.bind(arg.arg)
        for name, value, node in bindings.imports:
            if name in bindings.assigned and value in CHECKED_IMPORTS:
                self.ambiguous.append(node)
        scope = _Scope(parent, bindings, is_class)
        self.all_scopes.append(scope)
        return scope

    def _find_write_owner(self, scope: _Scope, name: str) -> _Scope | None:
        owner = self.root if name in scope.bindings.globals else scope.parent
        while owner is not None and name not in owner.bindings.names:
            owner = owner.parent
        if owner is None or owner is scope:
            return None
        return owner

    def _invalidate_owner_binding(self, owner: _Scope, name: str) -> None:
        for imported_name, value, node in owner.bindings.imports:
            if imported_name == name and value in CHECKED_IMPORTS:
                self.ambiguous.append(node)
        owner.bindings.names[name] = None

    def invalidate_nonlocal_writes(self) -> None:
        for scope in self.all_scopes:
            writes = scope.bindings.names.keys() & (
                scope.bindings.globals | scope.bindings.nonlocals
            )
            for name in writes:
                owner = self._find_write_owner(scope, name)
                if owner is not None:
                    self._invalidate_owner_binding(owner, name)

    @override
    def visit_Name(self, node: ast.Name) -> None:
        if not self.scope.is_class:
            return
        if isinstance(node.ctx, ast.Load):
            snapshot = _Bindings(self.module)
            snapshot.names = self.scope.bindings.names.copy()
            snapshot.globals = self.scope.bindings.globals.copy()
            self.nodes[node] = _Scope(self.scope.parent, snapshot, is_class=True)
        elif isinstance(node.ctx, ast.Del):
            self.scope.bindings.names.pop(node.id, None)
        else:
            self.scope.bindings.bind(node.id)

    @override
    def visit_Assign(self, node: ast.Assign) -> None:
        self.visit(node.value)
        for target in node.targets:
            self.visit(target)

    @override
    def visit_AnnAssign(self, node: ast.AnnAssign) -> None:
        self.visit(node.annotation)
        if node.value is not None:
            self.visit(node.value)
            self.visit(node.target)

    @override
    def visit_Import(self, node: ast.Import | ast.ImportFrom) -> None:
        if self.scope.is_class:
            self.scope.bindings.visit(node)

    visit_ImportFrom = visit_Import

    @override
    def visit(self, node: ast.AST) -> None:
        self.nodes[node] = self.scope
        super().visit(node)

    def resolve(self, node: ast.expr) -> str:
        if isinstance(node, ast.Name):
            return self.nodes[node].lookup(node.id)
        if isinstance(node, ast.Attribute):
            base = self.resolve(node.value)
            return f"{base}.{node.attr}" if base else ""
        return ""

    def is_root_name(self, node: ast.expr, names: set[str]) -> bool:
        """Return whether node references one of names from module scope."""
        if not isinstance(node, ast.Name) or node.id not in names:
            return False
        scope: _Scope | None = self.nodes.get(node)
        while scope is not None and scope is not self.root:
            if node.id in scope.bindings.names:
                return False
            if node.id in scope.bindings.globals:
                return True
            scope = scope.parent
        return scope is self.root

    def bind_type_parameters(
        self, parameters: list[ast.type_param], *, visit_bounds: bool = True
    ) -> None:
        for parameter in parameters:
            if isinstance(parameter, (ast.TypeVar, ast.ParamSpec, ast.TypeVarTuple)):
                self.scope.bindings.bind(parameter.name)
                self.scope.type_parameters.add(parameter.name)
        if visit_bounds:
            for parameter in parameters:
                self.visit(parameter)

    @override
    def visit_FunctionDef(self, node: ast.FunctionDef | ast.AsyncFunctionDef) -> None:
        for value in [
            *node.decorator_list,
            *node.args.defaults,
            *node.args.kw_defaults,
        ]:
            if value is not None:
                self.visit(value)
        previous = self.scope
        self.scope = self.make_scope([], previous)
        self.bind_type_parameters(node.type_params)
        for arg in [
            *node.args.posonlyargs,
            *node.args.args,
            *node.args.kwonlyargs,
            node.args.vararg,
            node.args.kwarg,
        ]:
            if arg is not None and arg.annotation is not None:
                self.visit(arg.annotation)
        if node.returns is not None:
            self.visit(node.returns)
        self.scope = self.make_scope(node.body, previous.closure(), node.args)
        self.bind_type_parameters(node.type_params, visit_bounds=False)
        for statement in node.body:
            self.visit(statement)
        self.scope = previous
        if previous.is_class:
            previous.bindings.bind(node.name)

    visit_AsyncFunctionDef = visit_FunctionDef

    @override
    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        for value in node.decorator_list:
            self.visit(value)
        previous = self.scope
        self.scope = self.make_scope([], previous)
        self.bind_type_parameters(node.type_params)
        for value in [*node.bases, *node.keywords]:
            self.visit(value)
        self.scope = self.make_scope(node.body, previous.closure(), is_class=True)
        self.class_scopes[node] = self.scope
        self.scope.bindings.names.clear()
        self.bind_type_parameters(node.type_params, visit_bounds=False)
        for statement in node.body:
            self.visit(statement)
        self.scope = previous
        if previous.is_class:
            previous.bindings.bind(node.name)

    @override
    def visit_TypeAlias(self, node: ast.TypeAlias) -> None:
        self.visit(node.name)
        previous = self.scope
        self.scope = self.make_scope([], previous)
        self.bind_type_parameters(node.type_params)
        self.visit(node.value)
        self.scope = previous

    @override
    def visit_Lambda(self, node: ast.Lambda) -> None:
        self.visit(node.args)
        previous = self.scope
        self.scope = self.make_scope([], previous.closure(), node.args)
        self.scope.bindings.visit(node.body)
        self.visit(node.body)
        self.scope = previous

    def visit_comprehension_scope(
        self,
        node: ast.ListComp | ast.SetComp | ast.DictComp | ast.GeneratorExp,
    ) -> None:
        self.visit(node.generators[0].iter)
        previous = self.scope
        self.scope = self.make_scope([], previous.closure())
        for generator in node.generators:
            self.scope.bindings.visit(generator.target)
        for index, generator in enumerate(node.generators):
            if index:
                self.visit(generator.iter)
            self.visit(generator.target)
            for condition in generator.ifs:
                self.visit(condition)
        if isinstance(node, ast.DictComp):
            self.visit(node.key)
            if node.value is not None:
                self.visit(node.value)
        else:
            self.visit(node.elt)
        self.scope = previous

    visit_ListComp = visit_comprehension_scope
    visit_SetComp = visit_comprehension_scope
    visit_DictComp = visit_comprehension_scope
    visit_GeneratorExp = visit_comprehension_scope
