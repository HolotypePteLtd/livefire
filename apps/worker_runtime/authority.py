"""Private, game-scoped accounts on the operator's hosted PDS."""

import base64
from contextlib import closing
import http.client
import json
import os
import re
import time
from urllib.parse import urlencode, urlsplit
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, utils

import server
from executor import encode

schema = """
CREATE TABLE IF NOT EXISTS authorities(scope TEXT PRIMARY KEY, private_key BLOB NOT NULL, did TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS rule_grants(scope TEXT,release TEXT,PRIMARY KEY(scope,release));
CREATE TABLE IF NOT EXISTS write_grants(scope TEXT,release TEXT,collection TEXT, PRIMARY KEY(scope,release,collection));
CREATE TABLE IF NOT EXISTS rulings_budget(scope TEXT, actor TEXT, started INTEGER);
CREATE INDEX IF NOT EXISTS rulings_time ON rulings_budget(started);
"""


class RpcError(Exception):
    def __init__(self, status, payload):
        self.status, self.payload, self.code = status, payload, payload.get("error")


def rpc(origin, path, data=None, token=None):
    started = time.perf_counter_ns()
    status = 503
    try:
        result = _rpc(origin, path, data, token)
        status = 200
        return result
    except RpcError as error:
        status = error.status
        raise
    finally:
        server.observe(
            "pds" if path.startswith("/xrpc/") else "identity", status, started
        )


def _rpc(origin, path, data=None, token=None):
    target = urlsplit(origin)
    if (
        target.scheme != "https"
        or not target.hostname
        or target.username
        or target.password
        or target.query
        or target.fragment
        or target.path not in ("", "/")
    ):
        raise server.Refused(503, "Invalid authority host configuration.")
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    with closing(
        http.client.HTTPSConnection(target.hostname, target.port or 443, timeout=6)
    ) as conn:
        conn.request(
            "GET" if data is None else "POST",
            path,
            None if data is None else encode(data),
            headers,
        )
        response = conn.getresponse()
        raw = response.read(150001)
        if len(raw) > 150000:
            raise server.Refused(502, "Repository response exceeds limit.")
        value = json.loads(raw)
        if not 200 <= response.status < 300:
            raise RpcError(response.status, value)
        return value


def b64(value):
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


def assertion(key, did, nonce):
    data = (
        b64(encode({"alg": "ES256"}))
        + "."
        + b64(encode({"iss": did, "sub": did, "nonce": nonce, "iat": int(time.time())}))
    )
    r, s = utils.decode_dss_signature(
        key.sign(data.encode(), ec.ECDSA(hashes.SHA256()))
    )
    return data + "." + b64(r.to_bytes(32, "big") + s.to_bytes(32, "big"))


def authority(scope, provision=False, read_only=False):
    node = os.environ.get("WORKER_AUTHORITY_NODE")
    pds = os.environ.get("WORKER_AUTHORITY_PDS")
    if not node or not pds:
        raise server.Refused(503, "This host has no referee PDS configured.")
    with closing(server.connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT * FROM authorities WHERE scope=?", (scope,)).fetchone()
        if not row:
            if not provision:
                raise server.Refused(
                    403, "The publisher must enable a referee for this game."
                )
            key = ec.generate_private_key(ec.SECP256R1())
            db.execute(
                "INSERT INTO authorities VALUES(?,?,NULL)",
                (
                    scope,
                    server.box().encrypt(
                        key.private_numbers().private_value.to_bytes(32, "big")
                    ),
                ),
            )
            did = None
        else:
            if read_only and row["did"]:
                return Repository(row["did"], pds, None)
            key = ec.derive_private_key(
                int.from_bytes(server.box().decrypt(row["private_key"]), "big"),
                ec.SECP256R1(),
            )
            did = row["did"]
    if did:
        for attempt in range(3):
            nonce = rpc(node, "/ident/nonce?" + urlencode({"did": did}))["nonce"]
            try:
                session = rpc(
                    node,
                    "/ident/recover",
                    {
                        "did": did,
                        "nonce": nonce,
                        "assertion": assertion(key, did, nonce),
                    },
                )
                break
            except RpcError as err:
                if (
                    attempt == 2
                    or not isinstance(err.code, dict)
                    or err.code.get("code") != "invalid_nonce"
                ):
                    raise
    elif provision:
        pub = key.public_key().public_numbers()
        data = {
            "rotationPubJwk": {
                "kty": "EC",
                "crv": "P-256",
                "x": b64(pub.x.to_bytes(32, "big")),
                "y": b64(pub.y.to_bytes(32, "big")),
            }
        }
        try:
            session = rpc(node, "/ident/device-account", data)
        except RpcError as err:
            if not isinstance(err.code, dict):
                raise
            # Recovery challenges include the account DID and nonce at top level.
            if err.payload.get("error", {}).get("code") != "recovery_required":
                raise
            did, nonce = err.payload["did"], err.payload["nonce"]
            session = rpc(
                node,
                "/ident/device-account",
                {**data, "nonce": nonce, "assertion": assertion(key, did, nonce)},
            )
    else:
        raise server.Refused(403, "Referee setup is incomplete.")
    actual = session.get("did", "")
    if (
        not re.fullmatch("did:plc:[a-z2-7]{24}", actual)
        or (did and did != actual)
        or session.get("pdsUrl", "").rstrip("/") != pds.rstrip("/")
        or not session.get("accessJwt")
    ):
        raise server.Refused(502, "Unexpected referee account.")
    with closing(server.connect()) as db, db:
        if not db.execute(
            "UPDATE authorities SET did=? WHERE scope=? AND (did IS NULL OR did=?)",
            (actual, scope, actual),
        ).rowcount:
            raise server.Refused(409, "Referee identity changed.")
    return Repository(actual, pds, session["accessJwt"])


class Repository:
    def __init__(self, did, pds, token):
        self.did, self.pds, self.token = did, pds, token

    def record(self, collection, key):
        try:
            return rpc(
                self.pds,
                "/xrpc/com.atproto.repo.getRecord?"
                + urlencode({"repo": self.did, "collection": collection, "rkey": key}),
            )
        except RpcError as err:
            if err.code == "RecordNotFound":
                return None
            raise

    def head(self):
        return rpc(
            self.pds,
            "/xrpc/com.atproto.sync.getLatestCommit?" + urlencode({"did": self.did}),
        )["cid"]

    def apply(self, commit, writes):
        return rpc(
            self.pds,
            "/xrpc/com.atproto.repo.applyWrites",
            {"repo": self.did, "swapCommit": commit, "writes": writes},
            self.token,
        )


def approved_collection(name):
    return (
        isinstance(name, str)
        and len(name) <= 240
        and re.fullmatch(
            r"(?:[a-z][a-z0-9-]{0,61}\.){2,}[A-Za-z][A-Za-z0-9]{0,62}", name
        )
        and not name.startswith(("com.atproto.", "app.bsky.", "sg.com.holotype.game."))
    )


def create_scoped_record(row, name, arg):
    collection = name.removeprefix("repo.create:")
    if (
        not approved_collection(collection)
        or not isinstance(arg, dict)
        or arg.get("$type") != collection
        or len(encode(arg)) > 16384
    ):
        raise server.Refused(400, "Invalid game record.")
    if not row["actor"]:
        raise server.Refused(401, "Sign in to create public game records.")
    with closing(server.connect()) as db:
        if not db.execute(
            "SELECT 1 FROM write_grants WHERE scope=? AND release=? AND collection=?",
            (row["scope"], row["release"], collection),
        ).fetchone():
            raise server.Refused(403, "Publisher has not approved this collection.")
    repo = authority(row["scope"])
    key = server.fingerprint([row["id"], row["step"], collection])
    current = repo.record(collection, key)
    if not current:
        try:
            rpc(
                repo.pds,
                "/xrpc/com.atproto.repo.createRecord",
                {
                    "repo": repo.did,
                    "collection": collection,
                    "rkey": key,
                    "record": arg,
                },
                repo.token,
            )
        except (RpcError, ConnectionError, TimeoutError):
            pass
        current = repo.record(collection, key)
    if not current:
        raise server.Refused(503, "Game repository write unconfirmed.")
    if current.get("value") != arg:
        raise server.Refused(409, "Conflicting record at this step.")
    return {"uri": current["uri"], "cid": current["cid"]}
