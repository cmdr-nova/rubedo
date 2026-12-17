#!/usr/bin/env python3
"""Verifies that a Go module's gomod2nix.toml matches its go.mod.

gomod2nix builds with GO_NO_VENDOR_CHECKS=1, which skips Go's vendor/modules.txt
check. Without this check, a dependency version bump in go.mod would silently
build against the old locked version in gomod2nix.toml.

Usage: test/checks/gomod2nix_lock.py [module_dir]
"""

import json
import os
import shutil
import sys
import tomllib
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import subproc

ROOT = Path(__file__).resolve().parents[2]


@dataclass(frozen=True, slots=True)
class LockedModule:
    version: str
    replaced: str | None


def _as_object(value: object, context: str) -> dict[str, object]:
    if not isinstance(value, dict):
        raise TypeError(f"{context}: expected object")
    out: dict[str, object] = {}
    for key, item in value.items():
        if not isinstance(key, str):
            raise TypeError(f"{context}: expected string keys")
        out[key] = item
    return out


def _as_str(value: object, context: str) -> str:
    if not isinstance(value, str):
        raise TypeError(f"{context}: expected string")
    return value


def _as_optional_str(value: object, context: str) -> str | None:
    if value is None:
        return None
    return _as_str(value, context)


def _load_expected(go_mod: Path) -> dict[str, LockedModule]:
    go_bin = shutil.which("go")
    if go_bin is None:
        raise FileNotFoundError("go executable not found on PATH")
    env = {**os.environ, "GOTOOLCHAIN": "local"}
    raw = subproc.check_output(
        [go_bin, "mod", "edit", "-json", str(go_mod)],
        env=env,
        text=True,
    )
    parsed = _as_object(json.loads(raw), str(go_mod))

    replaces: dict[tuple[str, str], tuple[str, str | None]] = {}
    raw_replaces = parsed.get("Replace") or []
    if not isinstance(raw_replaces, list):
        raise TypeError(f"{go_mod}: Replace must be a list")
    for entry in raw_replaces:
        obj = _as_object(entry, f"{go_mod} Replace")
        old = _as_object(obj.get("Old"), f"{go_mod} Replace.Old")
        new = _as_object(obj.get("New"), f"{go_mod} Replace.New")
        old_path = _as_str(old.get("Path"), f"{go_mod} Replace.Old.Path")
        old_ver = (
            _as_optional_str(old.get("Version"), f"{go_mod} Replace.Old.Version") or ""
        )
        new_path = _as_str(new.get("Path"), f"{go_mod} Replace.New.Path")
        new_ver = _as_optional_str(new.get("Version"), f"{go_mod} Replace.New.Version")
        replaces[old_path, old_ver] = (new_path, new_ver)

    expected: dict[str, LockedModule] = {}
    raw_requires = parsed.get("Require") or []
    if not isinstance(raw_requires, list):
        raise TypeError(f"{go_mod}: Require must be a list")
    for entry in raw_requires:
        obj = _as_object(entry, f"{go_mod} Require")
        path = _as_str(obj.get("Path"), f"{go_mod} Require.Path")
        version = _as_str(obj.get("Version"), f"{go_mod} Require.Version")
        replacement = replaces.get((path, version)) or replaces.get((path, ""))
        if replacement is not None:
            new_path, new_ver = replacement
            if not new_ver:
                continue
            expected[path] = LockedModule(version=new_ver, replaced=new_path)
        else:
            expected[path] = LockedModule(version=version, replaced=None)
    return expected


def _load_actual(lock_path: Path) -> dict[str, LockedModule]:
    with lock_path.open("rb") as handle:
        data = tomllib.load(handle)
    mods = _as_object(data.get("mod"), f"{lock_path} [mod]")
    actual: dict[str, LockedModule] = {}
    for path, raw_entry in mods.items():
        entry = _as_object(raw_entry, f"{lock_path} [mod.{path!r}]")
        version = _as_str(entry.get("version"), f"{lock_path} [mod.{path!r}].version")
        hash_value = _as_str(entry.get("hash"), f"{lock_path} [mod.{path!r}].hash")
        if not hash_value:
            raise ValueError(f"{lock_path} [mod.{path!r}].hash must not be empty")
        replaced = _as_optional_str(
            entry.get("replaced"), f"{lock_path} [mod.{path!r}].replaced"
        )
        actual[path] = LockedModule(version=version, replaced=replaced)
    return actual


def _format_mod(mod: LockedModule) -> str:
    if mod.replaced is not None:
        return f"{mod.version} (replaced by {mod.replaced})"
    return mod.version


def check_directory(module_dir: Path) -> list[str]:
    go_mod = module_dir / "go.mod"
    lock_path = module_dir / "gomod2nix.toml"
    if not lock_path.is_file():
        return [f"missing {lock_path}"]

    expected = _load_expected(go_mod)
    actual = _load_actual(lock_path)
    errors: list[str] = []

    for path in sorted(set(expected) | set(actual)):
        exp = expected.get(path)
        act = actual.get(path)
        if exp is None:
            assert act is not None
            errors.append(f"extra in {lock_path}: {path} {_format_mod(act)}")
        elif act is None:
            errors.append(f"missing from {lock_path}: {path} {_format_mod(exp)}")
        elif exp != act:
            errors.append(
                f"mismatch for {path}: go.mod expects {_format_mod(exp)}, "
                f"{lock_path} has {_format_mod(act)}"
            )
    return errors


def main(argv: list[str]) -> int:
    rel_dir = Path(argv[1]) if len(argv) > 1 else Path("cli")
    module_dir = rel_dir if rel_dir.is_absolute() else ROOT / rel_dir
    errors = check_directory(module_dir)
    if errors:
        for line in errors:
            print(line, file=sys.stderr)
        lock_rel = rel_dir / "gomod2nix.toml"
        print(
            f"Run `gomod2nix generate --dir {rel_dir}` inside `nix develop` "
            f"to update {lock_rel}.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
