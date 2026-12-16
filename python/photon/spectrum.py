"""Resolve a paired Spectrum line and renew its bearer token before expiry."""

import asyncio
import base64
import http.client
import json
import math
import os
import re
import time
from pathlib import Path
from urllib.parse import quote, urlsplit

from photon.wire import Client


def phone(value: object) -> str:
    return re.sub(r"[^+0-9]", "", value) if isinstance(value, str) else ""


class Spectrum:
    def __init__(self, pair: dict[str, object]) -> None:
        self.host = urlsplit(
            os.environ.get("PHOTON_SPECTRUM_HOST") or "https://spectrum.photon.codes"
        )
        project_id = str(pair["projectId"])
        project_secret = str(pair["projectSecret"])
        self.path = "/projects/" + quote(project_id, safe="") + "/"
        self.auth = (
            "Basic "
            + base64.b64encode((project_id + ":" + project_secret).encode()).decode()
        )
        assigned = pair["assignedNumber"]
        self.assigned: str | None = assigned if isinstance(assigned, str) else None
        self.recipient = str(pair["recipient"])
        self.plan = ""
        self.instance = ""
        self.cached = ""
        self.refresh_at = 0.0
        self.lock = asyncio.Lock()

    def request(self, method: str, path: str) -> object:
        host = self.host.hostname
        if not host or self.host.username is not None:
            raise ValueError("invalid Spectrum host")
        if self.host.scheme == "https":
            conn = http.client.HTTPSConnection(host, self.host.port, timeout=10)
        elif self.host.scheme == "http" and host in ("localhost", "127.0.0.1", "::1"):
            conn = http.client.HTTPConnection(host, self.host.port, timeout=10)
        else:
            raise ValueError("Spectrum requires HTTPS")
        try:
            conn.request(method, self.path + path, headers={"Authorization": self.auth})
            response = conn.getresponse()
            if response.status // 100 != 2:
                raise ValueError("Spectrum request failed")
            data = json.loads(response.read(8 << 20))
            if isinstance(data, dict):
                if data.get("succeed") is False or data.get("error"):
                    raise ValueError("Spectrum request failed")
                return data if data.get("data") is None else data["data"]
            return data
        finally:
            conn.close()

    def _select_plan(self, data: dict[str, object]) -> None:
        match data.get("type"):
            case str() as plan:
                self.plan = plan
            case _:
                raise ValueError("invalid Spectrum plan")
        if self.plan != "dedicated":
            return
        match data.get("numbers"):
            case dict() as numbers:
                self.instance = next(
                    (
                        key
                        for key, n in numbers.items()
                        if isinstance(key, str)
                        and self.assigned
                        and phone(n) == self.assigned
                    ),
                    "",
                )
            case _:
                self.instance = ""
        if not re.fullmatch(r"[a-zA-Z0-9-]+", self.instance):
            raise ValueError("no assigned dedicated line")

    def _extract_token(self, data: dict[str, object]) -> tuple[str, float]:
        if self.instance:
            auth = data.get("auth")
            token = auth.get(self.instance) if isinstance(auth, dict) else None
        else:
            token = data.get("token")
        match data.get("expiresIn"):
            case int() | float() as raw_lifetime if not isinstance(raw_lifetime, bool):
                lifetime = float(raw_lifetime)
            case _:
                raise ValueError("invalid Spectrum token")
        if (
            not isinstance(token, str)
            or not token
            or not math.isfinite(lifetime)
            or lifetime <= 0
        ):
            raise ValueError("invalid Spectrum token")
        return token, lifetime

    async def token(self) -> str:
        async with self.lock:
            if time.monotonic() < self.refresh_at:
                return self.cached
            raw = await asyncio.to_thread(self.request, "POST", "imessage/tokens")
            match raw:
                case dict() as data:
                    pass
                case _:
                    raise ValueError("invalid Spectrum token response")
            if not self.plan:
                self._select_plan(data)
            if (
                self.plan not in ("shared", "dedicated")
                or data.get("type") != self.plan
            ):
                raise ValueError("invalid Spectrum plan")
            token, lifetime = self._extract_token(data)
            self.cached = token
            self.refresh_at = time.monotonic() + lifetime - min(lifetime / 10, 30)
            return token

    async def connect(self) -> tuple[Client, str, str | None]:
        users = await asyncio.to_thread(self.request, "GET", "users/")
        if isinstance(users, dict):
            users = users.get("users", users.get("items"))
        matches = (
            [
                u
                for u in users
                if isinstance(u, dict) and phone(u.get("phoneNumber")) == self.recipient
            ]
            if isinstance(users, list)
            else []
        )
        if matches:
            user = next(
                (u for u in matches if (u.get("meta") or {}).get("opt_in")), matches[0]
            )
            n = phone(user.get("assignedPhoneNumber"))
            if re.fullmatch(r"\+[1-9][0-9]{7,14}", n):
                self.assigned = n
        await self.token()
        if self.instance:
            return (
                Client(self.instance + ".imsg.photon.codes:443", self.token),
                "",
                self.assigned,
            )
        return (
            Client(
                os.environ.get("SPECTRUM_IMESSAGE_ADDRESS")
                or "imessage.spectrum.photon.codes:443",
                self.token,
            ),
            "any;-;" + self.recipient,
            self.assigned,
        )


async def connect(recipient: str) -> tuple[Client, str, str | None]:
    if path := os.environ.get("PHOTON_PROJECT_FILE"):
        pair = json.loads(await asyncio.to_thread(Path(path).read_bytes))
        if (
            pair["projectId"] != os.environ["PHOTON_PROJECT_ID"]
            or pair["recipient"] != recipient
        ):
            raise ValueError("Photon pairing changed")
        return await Spectrum(pair).connect()
    token = os.environ.get("PHOTON_TOKEN", "")
    if file := os.environ.get("ALBEDO_PHOTON_TOKEN_FILE"):
        token = (await asyncio.to_thread(Path(file).read_text)).strip()
    if not token.strip():
        raise ValueError("no Photon credentials")

    return Client(os.environ["PHOTON_ADDRESS"], token), "", None
