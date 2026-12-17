"""Frames whose text JSON cannot carry as the daemon reads it.

A path decoded with surrogateescape holds a lone surrogate, and a float can
be NaN or infinite. The daemon's JSON reader refuses both, so the kernel's
link refuses to send them rather than have its kernel abandoned. A frame
that only shows text (a file-change trace, an error) must still arrive, and
a remote call's result must still reach its caller, exactly when it is a
value. Before this, the trace was dropped with an encoder error in the
cell's output, and a remote invoke never got its reply. These need a real
kernel's frames, with no daemon.
"""

import math
import sys
from contextlib import closing
from typing import cast

from kernel_owner_support import ROOT, Kernel

sys.path.insert(0, str(ROOT / "python"))
import albedo_values

FUNCTIONS = """
import os
def nan():
    return float("nan")
def infinities():
    return [float("inf"), {"low": float("-inf")}]
def lone():
    return os.fsdecode(b"/tmp/x\\xff")
def fails():
    raise FileNotFoundError(os.fsdecode(b"/nowhere/\\xff"))
"""


def test_a_trace_naming_an_undecodable_path_is_delivered() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        done = kernel.execute(
            "import os\n"
            "try:\n"
            "    open(os.fsdecode(b'/nonexistent/\\xff'))\n"
            "except FileNotFoundError:\n"
            "    pass\n"
        )
        assert done["status"] == "ok", done
        assert "not delivered" not in done["output"]
        [trace] = [f for f in kernel.observed("trace") if f["id"] == done["id"]]
        targets = [a["target"] for a in trace["trace"]["activities"]]
        assert "/nonexistent/\ufffd" in targets


def test_a_remote_result_holding_nan_or_a_lone_surrogate_is_answered() -> None:
    with closing(Kernel(["run", "files"])) as kernel:
        assert kernel.execute(FUNCTIONS)["status"] == "ok"
        nan = kernel.invoke("nan", name="nan")
        assert nan["ok"], nan
        assert math.isnan(cast("float", albedo_values.decode(nan["value"])))
        infinities = kernel.invoke("inf", name="infinities")
        assert albedo_values.decode(infinities["value"]) == [
            math.inf,
            {"low": -math.inf},
        ]
        lone = kernel.invoke("lone", name="lone")
        assert albedo_values.decode(lone["value"]) == "/tmp/x\udcff"
        failed = kernel.invoke("fails", name="fails")
        assert not failed["ok"]
        assert failed["error"]["ename"] == "FileNotFoundError"
