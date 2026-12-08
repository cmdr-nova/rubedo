"""Values crossing a kernel connection; process and reference ownership stay
with callers."""

import base64
import dataclasses
import importlib
import math
from typing import cast

import albedo_api


class InvalidValue(ValueError):
    """A peer supplied an invalid encoded value."""


class Unencodable(Exception):
    """The value cannot cross the connection; it stays a live remote reference."""


def _encode_dict(value: dict[object, object], depth: int) -> object:
    if all(isinstance(key, str) and _utf8(key) for key in value) and (
        frozenset(value) not in _MARKERS
    ):
        return {key: encode(item, depth + 1) for key, item in value.items()}
    # Keys a JSON object cannot hold as they are, or a key set the decoder
    # reads as a marker: the pairs, each key encoded as a value.
    return {
        "__dict__": [
            [encode(key, depth + 1), encode(item, depth + 1)]
            for key, item in value.items()
        ]
    }


def _encode_sequence(value: list[object] | tuple[object, ...], depth: int) -> object:
    if type(value) is list:
        return [encode(item, depth + 1) for item in value]
    cls = type(value)
    try:
        return {
            "__list__": cls.__module__ + "." + cls.__qualname__,
            "items": [encode(item, depth + 1) for item in value],
        }
    except TypeError, ValueError:
        raise Unencodable from None


def _encode_structured(value: object, depth: int) -> object:
    if isinstance(value, dict) and type(value) is dict:
        return _encode_dict(value, depth)
    if isinstance(value, albedo_api.Record):
        cls = type(value)
        return {
            "__record__": cls.__module__ + "." + cls.__qualname__,
            "fields": {
                str(key): encode(item, depth + 1) for key, item in value.items()
            },
        }
    if isinstance(value, (list, tuple)):
        return _encode_sequence(value, depth)
    if dataclasses.is_dataclass(value) and not isinstance(value, type):
        cls = type(value)
        try:
            return {
                "__class__": cls.__module__ + "." + cls.__qualname__,
                "fields": {
                    field.name: encode(getattr(value, field.name), depth + 1)
                    for field in dataclasses.fields(value)
                },
            }
        except TypeError, ValueError, AttributeError:
            raise Unencodable from None
    raise Unencodable


def encode(value: object, depth: int = 0) -> object:
    """One value as connection-crossable JSON; Unencodable means a live reference.

    Dataclasses and list subclasses carry their class so the owner rebuilds the
    real object and remote results read exactly like local ones.
    """
    if depth > 32:
        raise Unencodable
    if isinstance(value, albedo_api.OutputPage):
        return {
            "__class__": "albedo_api.OutputPage",
            "fields": {"text": str(value), "next_offset": value.next_offset},
        }
    if isinstance(value, float) and not math.isfinite(value):
        # JSON has no NaN or infinity that every reader takes.
        return {"__float__": repr(value)}
    if isinstance(value, str) and not _utf8(value):
        # A lone surrogate, as a path decoded with surrogateescape holds.
        return {
            "__str__": base64.b64encode(value.encode("utf-8", "surrogatepass")).decode(
                "ascii"
            )
        }
    if value is None or isinstance(value, (bool, int, float, str)):
        return value
    if isinstance(value, (bytes, bytearray, memoryview)):
        return {"__bytes__": base64.b64encode(bytes(value)).decode("ascii")}
    return _encode_structured(value, depth)


# The key sets `decode` reads as something other than a plain dict.
_MARKERS = {
    frozenset(keys)
    for keys in (
        ["__bytes__"],
        ["__float__"],
        ["__str__"],
        ["__dict__"],
        ["__class__", "fields"],
        ["__record__", "fields"],
        ["__list__", "items"],
    )
}


def _utf8(text: str) -> bool:
    try:
        text.encode("utf-8")
    except UnicodeEncodeError:
        return False
    return True


def _load_class(marker: str) -> type[object]:
    """The class a wire marker names; both bundles are identical, so it exists."""
    parts = marker.split(".")
    for end in range(len(parts) - 1, 0, -1):
        module = ".".join(parts[:end])
        try:
            obj: object = importlib.import_module(module)
        except ModuleNotFoundError as error:
            missing = error.name
            if missing is None or not (
                module == missing or module.startswith(missing + ".")
            ):
                raise
        else:
            for part in parts[end:]:
                obj = getattr(obj, part)
            break
    else:
        raise ModuleNotFoundError(marker)
    # Markers are expected to name classes. Preserve the constructor lookup
    # for existing peers, with the branch-specific fallback on call failure.
    return cast("type[object]", obj)  # noqa: AL027 -- dynamic class lookup from remote marker.


def _decode_dict_pairs(raw: list[object], depth: int) -> dict[object, object]:
    pairs = [
        (decode(pair[0], depth + 1), decode(pair[1], depth + 1))
        for pair in raw
        if isinstance(pair, list) and len(pair) == 2
    ]
    if len(pairs) != len(raw):
        raise InvalidValue("invalid remote dict encoding")
    try:
        return dict(pairs)
    except TypeError as error:
        raise InvalidValue("unhashable remote dict key") from error


def _build_class(name: str, fields: dict[str, object]) -> object:
    try:
        return _load_class(name)(**fields)
    except Exception:  # noqa: BLE001
        return fields


def _build_record(name: str, fields: dict[str, object]) -> object:
    try:
        return _load_class(name)(fields)
    except Exception:  # noqa: BLE001
        return fields


def _build_list(name: str, items: list[object]) -> object:
    try:
        return _load_class(name)(items)
    except Exception:  # noqa: BLE001
        return items


def _decode_tagged_object(value: dict[str, object], depth: int) -> tuple[bool, object]:
    keys = set(value)
    cls_name = value.get("__class__")
    raw_fields = value.get("fields")
    if (
        keys == {"__class__", "fields"}
        and isinstance(cls_name, str)
        and isinstance(raw_fields, dict)
    ):
        fields = {str(key): decode(item, depth + 1) for key, item in raw_fields.items()}
        return True, _build_class(cls_name, fields)
    rec_name = value.get("__record__")
    if (
        keys == {"__record__", "fields"}
        and isinstance(rec_name, str)
        and isinstance(raw_fields, dict)
    ):
        fields = {str(key): decode(item, depth + 1) for key, item in raw_fields.items()}
        return True, _build_record(rec_name, fields)
    list_name = value.get("__list__")
    raw_items = value.get("items")
    if (
        keys == {"__list__", "items"}
        and isinstance(list_name, str)
        and isinstance(raw_items, list)
    ):
        items = [decode(item, depth + 1) for item in raw_items]
        return True, _build_list(list_name, items)
    return False, None


def _decode_dict(value: dict[str, object], depth: int) -> object:
    keys = set(value)
    raw_bytes = value.get("__bytes__")
    if keys == {"__bytes__"} and isinstance(raw_bytes, str):
        try:
            return base64.b64decode(raw_bytes, validate=True)
        except ValueError as error:
            raise InvalidValue("invalid remote byte encoding") from error
    raw_float = value.get("__float__")
    if (
        keys == {"__float__"}
        and isinstance(raw_float, str)
        and raw_float
        in (
            "nan",
            "inf",
            "-inf",
        )
    ):
        return float(raw_float)
    raw_str = value.get("__str__")
    if keys == {"__str__"} and isinstance(raw_str, str):
        try:
            return base64.b64decode(raw_str, validate=True).decode(
                "utf-8", "surrogatepass"
            )
        except ValueError as error:
            raise InvalidValue("invalid remote text encoding") from error
    raw_dict = value.get("__dict__")
    if keys == {"__dict__"} and isinstance(raw_dict, list):
        return _decode_dict_pairs(raw_dict, depth)
    matched, decoded = _decode_tagged_object(value, depth)
    if matched:
        return decoded
    return {key: decode(item, depth + 1) for key, item in value.items()}


def decode(value: object, depth: int = 0) -> object:
    """Rebuild real objects from wire values, so remote results read like local ones.

    Nesting deeper than `encode` allows raises `InvalidValue` instead of
    exhausting the stack on what a peer sends.
    """
    if depth > 32:
        raise InvalidValue("remote value nests too deeply")
    if isinstance(value, dict):
        return _decode_dict(value, depth)
    if isinstance(value, list):
        return [decode(item, depth + 1) for item in value]
    return value
