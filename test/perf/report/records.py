"""Perf runs as atproto records in okami.mom's repo, the store every page reads.

Each run is one `pet.nekomimi.albedo.perf.run` record with rkey = commit sha
(`<sha>-2`, ... when a commit runs again). Records hold strings and integers
only, since the atproto data model has no floats: `summary` is the JSON text
of the numbers pages compare, and the full results.json files are blobs.
Reads are public (listRecords and getBlob send CORS headers); writes use an
app password session.
"""

from __future__ import annotations

import json
import urllib.error
import urllib.parse
import urllib.request

DID = "did:plc:3rwz3xfw2crswgifqgc3g7zh"
HANDLE = "okami.mom"
COLLECTION = "pet.nekomimi.albedo.perf.run"
LIVE_COLLECTION = "pet.nekomimi.albedo.perf.live"
SITES = f"https://sites.wisp.place/{HANDLE}"
USER_AGENT = "albedo-perf (+https://tangled.org/okami.mom/albedo)"


def site_url(site):
    return f"{SITES}/{site}/"


def http(url, body=None, headers=None, method=None):
    request = urllib.request.Request(
        url,
        data=body,
        method=method,
        headers={"User-Agent": USER_AGENT, **(headers or {})},
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()


def pds():
    """The PDS endpoint named in okami.mom's DID document."""
    document = json.loads(http(f"https://plc.directory/{DID}"))
    return next(
        service["serviceEndpoint"]
        for service in document["service"]
        if service["id"] == "#atproto_pds"
    )


def is_main_push(record):
    return record["event"] == "push" and record["ref"] in ("main", "refs/heads/main")


class Repo:
    def __init__(self, password=None):
        self.endpoint = pds()
        self.token = None
        if password is not None:
            session = self.call(
                "com.atproto.server.createSession",
                {"identifier": HANDLE, "password": password},
            )
            self.token = session["accessJwt"]

    def url(self, method, **params):
        return f"{self.endpoint}/xrpc/{method}?{urllib.parse.urlencode(params)}"

    def call(self, method, payload):
        headers = {"Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        body = json.dumps(payload).encode()
        return json.loads(
            http(f"{self.endpoint}/xrpc/{method}", body, headers) or b"{}"
        )

    def runs(self):
        """Every run record's value with its rkey, in repo order."""
        runs, cursor = [], None
        while True:
            params = {"repo": DID, "collection": COLLECTION, "limit": 100}
            if cursor:
                params["cursor"] = cursor
            page = json.loads(http(self.url("com.atproto.repo.listRecords", **params)))
            for item in page["records"]:
                runs.append({**item["value"], "rkey": item["uri"].rsplit("/", 1)[1]})
            cursor = page.get("cursor")
            if not cursor or not page["records"]:
                return runs

    def exists(self, collection, rkey):
        try:
            http(
                self.url(
                    "com.atproto.repo.getRecord",
                    repo=DID,
                    collection=collection,
                    rkey=rkey,
                )
            )
        except urllib.error.HTTPError as error:
            if error.code == 400 and b"RecordNotFound" in error.read():
                return False
            raise
        return True

    def blob(self, reference):
        cid = reference["ref"]["$link"]
        return http(self.url("com.atproto.sync.getBlob", did=DID, cid=cid))

    def upload(self, data):
        headers = {
            "Content-Type": "application/json",
            "Authorization": f"Bearer {self.token}",
        }
        response = http(
            f"{self.endpoint}/xrpc/com.atproto.repo.uploadBlob", data, headers
        )
        return json.loads(response)["blob"]

    def claim(self, commit, make_value, collection=COLLECTION):
        """Create a record under the first free rkey; return (rkey, site).

        createRecord with an explicit rkey fails when the record exists, so two
        runs of one commit never share a record or a site. Live records have
        no site of their own; their site name is only the matching suffix.
        """
        for attempt in range(1, 100):
            suffix = "" if attempt == 1 else f"-{attempt}"
            rkey, site = commit + suffix, f"albedo-perf-{commit[:7]}{suffix}"
            taken = self.exists(collection, rkey) or (
                collection == COLLECTION and self.exists("place.wisp.fs", site)
            )
            if taken:
                continue
            payload = {
                "repo": DID,
                "collection": collection,
                "rkey": rkey,
                "record": {"$type": collection, **make_value(rkey, site)},
            }
            try:
                self.call("com.atproto.repo.createRecord", payload)
            except urllib.error.HTTPError:
                if self.exists(collection, rkey):
                    continue
                raise
            return rkey, site
        raise RuntimeError(f"no free record key for {commit}")

    def delete(self, rkey):
        self.call(
            "com.atproto.repo.deleteRecord",
            {"repo": DID, "collection": COLLECTION, "rkey": rkey},
        )
