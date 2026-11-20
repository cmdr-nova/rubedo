"""A restored kernel's classes are the classes its restored values belong to.

Each saved value is pickled on its own, so a reference from one to another
(an instance to its class, a function to a helper class) was saved as a
copy: after a restore, `isinstance(boxed, Box)` was False. Restoring needs a
real kernel's snapshot and restore frames, with no daemon.
"""

import os
import tempfile
import unittest

from kernel_owner_support import Kernel


class RestoredIdentityTest(unittest.TestCase):
    def restored(self, code: str, check: str) -> str:
        path = os.path.join(tempfile.mkdtemp(), "session.state")
        saved = Kernel()
        try:
            self.assertEqual(saved.execute(code)["status"], "ok")
            saved.send({"type": "snapshot", "id": "snap", "path": path})
            saved.wait_for(lambda f: f.get("id") == "snap")
        finally:
            saved.close()
        restored = Kernel()
        try:
            restored.send({"type": "restore", "id": "restore", "path": path})
            restored.wait_for(lambda f: f.get("id") == "restore")
            done = restored.execute(check)
        finally:
            restored.close()
        self.assertEqual(done["status"], "ok", done)
        return done["output"].strip()

    def test_a_restored_instance_is_still_an_instance_of_its_class(self) -> None:
        # Replaying Box's definition after its instances were restored bound
        # the name to a new class, so isinstance(boxed, Box) was False.
        self.assertEqual(
            self.restored(
                "class Box:\n    pass\nboxed = Box()",
                "print(isinstance(boxed, Box), type(boxed) is Box)",
            ),
            "True True",
        )


if __name__ == "__main__":
    unittest.main()
