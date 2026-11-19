"""Remote values cross a JSON boundary between Python runtimes."""

from dataclasses import dataclass
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
import albedo_link  # noqa: E402
from albedo_values import InvalidValue, Unencodable, decode, encode  # noqa: E402


def nested(depth: int) -> object:
    value: object = "leaf"
    for _ in range(depth):
        value = [value]
    return value


class RemoteValueTests(unittest.TestCase):
    @dataclass
    class Row:
        count: int

    def test_nested_dataclass_keeps_its_type_and_fields(self) -> None:
        row = self.Row(3)
        self.assertEqual(decode(json.loads(json.dumps(encode(row)))), row)

    def test_plain_dict_keeps_keys_that_resemble_output_page_fields(self) -> None:
        value = {"__output_page__": "x", "next_offset": 4}
        self.assertEqual(decode(json.loads(json.dumps(encode(value)))), value)

    def test_plain_values_round_trip_across_json(self) -> None:
        value = {"next_offset": 4, "items": [1, "two", None]}
        self.assertEqual(decode(json.loads(json.dumps(encode(value)))), value)

    def test_a_dict_keeps_keys_json_objects_cannot_hold(self) -> None:
        # A JSON object's keys are strings: these came back as {"None": 1},
        # {"1": "a", "False": "b"} and a key the link refused.
        for value in (
            {None: 1},
            {1: "a", False: "b", 2.5: "c", (1, "x"): "d", b"k": "e"},
            {"/tmp/\udcff": None},
        ):
            with self.subTest(value=value):
                wire = json.loads(albedo_link.encode(encode(value)))
                self.assertEqual(decode(wire), value)

    def test_a_dict_shaped_like_a_marker_stays_a_dict(self) -> None:
        # These decoded as bytes, an object built from a class name, a
        # record, or a list.
        for value in (
            {"__bytes__": ""},
            {"__class__": "builtins.dict", "fields": {}},
            {"__record__": "x", "fields": {}},
            {"__list__": "builtins.list", "items": []},
            {"__dict__": []},
        ):
            with self.subTest(value=value):
                wire = json.loads(albedo_link.encode(encode(value)))
                self.assertEqual(decode(wire), value)

    def test_a_peer_cannot_send_an_unhashable_dict_key(self) -> None:
        with self.assertRaises(InvalidValue):
            decode({"__dict__": [[[1], 2]]})

    def test_nesting_within_the_encode_cap_round_trips(self) -> None:
        value = nested(30)
        self.assertEqual(decode(json.loads(json.dumps(encode(value)))), value)

    def test_nesting_beyond_the_encode_cap_cannot_encode(self) -> None:
        with self.assertRaises(Unencodable):
            encode(nested(40))

    def test_deeply_nested_wire_input_raises_invalid_value(self) -> None:
        # A hostile or buggy peer can send nesting `encode` never produces;
        # decoding it must refuse, not exhaust the stack.
        with self.assertRaises(InvalidValue) as raised:
            decode(json.loads(json.dumps(nested(40))))
        self.assertIn("nests too deeply", str(raised.exception))

    def test_decode_of_legal_shapes_still_reaches_the_cap_and_no_earlier(self) -> None:
        self.assertEqual(decode(nested(32)), nested(32))
        with self.assertRaises(InvalidValue):
            decode(nested(40))
