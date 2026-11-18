"""Remote values cross a JSON boundary between Python runtimes."""

from dataclasses import dataclass
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
from albedo_values import decode, encode  # noqa: E402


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
