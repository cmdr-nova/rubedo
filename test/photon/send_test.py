"""A send Photon definitely refused is reported as refused; any other failure
is reported as uncertain, because the text may still have been delivered."""

import asyncio
import unittest
from typing import cast

from photon.session import send
from photon.wire import Client, Message, RpcError


class Refusing:
    """A Photon client whose every call ends with the given gRPC trailers."""

    def __init__(self, status: str, code: str) -> None:
        self.trailers = {"grpc-status": str(status), "error-code": code}

    async def unary(self, method: str, payload: bytes) -> Message:
        raise RpcError(self.trailers)


class SendTests(unittest.TestCase):
    def test_only_a_definite_refusal_is_reported_refused(self) -> None:
        command = {"op": "send", "id": 1, "text": "test", "idempotencyKey": "k"}
        for status, code, refused in [
            ("3", "invalidArgument", True),
            ("7", "tokenBlocked", True),
            ("14", "invalidArgument", False),
            ("3", "internalError", False),
        ]:
            with self.subTest(status=status, code=code):
                client = cast("Client", Refusing(status, code))
                reply = asyncio.run(send(client, "any;-;+15550101111", command))
                if refused:
                    self.assertEqual(reply, {"ok": True, "result": {"refused": code}})
                else:
                    self.assertFalse(reply["ok"])


if __name__ == "__main__":
    unittest.main()
