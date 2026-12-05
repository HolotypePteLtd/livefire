"""WSGI entry for the private, gateway-authenticated Livefire worker runtime."""

from contextlib import closing
import hashlib
import hmac
import http.client
from http import HTTPStatus
import json
import os
from pathlib import Path
import re
import sqlite3
import time
from urllib.parse import urlsplit

from cryptography.fernet import Fernet

from executor import encode


class Refused(Exception):
    def __init__(self, status, message):
        self.status, self.message = status, message


def connect():
    db = sqlite3.connect(Path(os.environ["WORKER_DATA"]) / "workers.sqlite3", timeout=5)
    db.row_factory = sqlite3.Row
    return db


def init_db():
    with closing(connect()) as db:
        db.executescript("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS runtime_metrics(day INTEGER, label TEXT, status INTEGER, samples INTEGER, duration_us INTEGER, PRIMARY KEY(day,label,status));
            CREATE TABLE IF NOT EXISTS bindings(
              scope TEXT, release TEXT, name TEXT, profile TEXT, credential BLOB,
              PRIMARY KEY(scope,release,name));
            CREATE TABLE IF NOT EXISTS invocations(
              id TEXT PRIMARY KEY, scope TEXT, actor TEXT, fingerprint TEXT,
              started INTEGER, status INTEGER, result BLOB);
            CREATE INDEX IF NOT EXISTS invocation_budget ON invocations(scope,started,actor);
        """)
        from jobs import schema

        db.executescript(schema)
        from authority import schema as authority_schema

        db.executescript(authority_schema)


def observe(label, status, started):
    # Fixed operator-defined labels only. Metrics never contain inputs,
    # record keys, account names or provider responses.
    day = int(time.time()) // 86400
    elapsed = max(0, (time.perf_counter_ns() - started) // 1000)
    try:
        with closing(connect()) as db, db:
            db.execute(
                "INSERT INTO runtime_metrics VALUES(?,?,?,1,?) ON CONFLICT(day,label,status) DO UPDATE SET samples=samples+1,duration_us=duration_us+excluded.duration_us",
                (day, label, status, elapsed),
            )
            db.execute("DELETE FROM runtime_metrics WHERE day<?", (day - 30,))
    except sqlite3.Error:
        pass


def profiles():
    return json.loads(Path(os.environ["WORKER_PROFILES"]).read_text())


def box():
    return Fernet(os.environ["WORKER_ENCRYPTION_KEY"].encode())


def configure(body):
    name, secret = body["binding"], body["secret"]
    if not isinstance(name, str) or not re.fullmatch("[a-z][a-z0-9_]{0,39}", name):
        raise Refused(400, "Invalid binding name.")
    if (
        not isinstance(secret, str)
        or len(secret) > 4096
        or any(ord(c) < 33 or ord(c) > 126 for c in secret)
    ):
        raise Refused(400, "Invalid credential.")
    key = (body["scope"], body["release"], name)
    with closing(connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        if body.get("allApproved") is True:
            if not secret:
                db.execute(
                    "DELETE FROM bindings WHERE scope=? AND name=?", (key[0], name)
                )
            elif body["profile"] in profiles():
                db.execute(
                    "UPDATE bindings SET credential=? WHERE scope=? AND name=? AND profile=?",
                    (box().encrypt(secret.encode()), key[0], name, body["profile"]),
                )
        if not secret:
            db.execute(
                "DELETE FROM bindings WHERE scope=? AND release=? AND name=?", key
            )
        else:
            if body["profile"] not in profiles():
                raise Refused(400, "Unknown operator provider profile.")
            db.execute(
                "INSERT OR REPLACE INTO bindings VALUES(?,?,?,?,?)",
                (*key, body["profile"], box().encrypt(secret.encode())),
            )
    return {"ok": True}


def fingerprint(value):
    return hashlib.sha256(
        json.dumps(
            value, sort_keys=True, allow_nan=False, separators=(",", ":")
        ).encode()
    ).hexdigest()


def provider_request(profile, credential, data, request_key):
    target = urlsplit(profile["url"])
    if (
        target.scheme != "https"
        or not target.hostname
        or target.username
        or target.password
        or target.fragment
    ):
        raise ValueError("Invalid operator endpoint")
    headers = {
        "Content-Type": "application/json",
        "Authorization": "Bearer " + credential,
        "Idempotency-Key": request_key,
    }
    # Profiles are operator-controlled. Neither a publisher nor a guest can choose the destination.
    with closing(
        http.client.HTTPSConnection(target.hostname, target.port or 443, timeout=6)
    ) as conn:
        path = target.path or "/"
        conn.request(
            "POST",
            path + ("?" + target.query if target.query else ""),
            encode(data),
            headers,
        )
        reply = conn.getresponse()
        if not 200 <= reply.status < 300:
            raise Refused(502, "Provider did not confirm success.")
        raw = reply.read(65537)
    if len(raw) > 65536:
        raise Refused(502, "Provider response too large.")
    value = json.loads(raw)[profile["resultField"]]
    if credential.encode() in encode(value) or credential in str(value):
        raise Refused(502, "Provider returned credential material.")
    return value


def invoke(body):
    from jobs import accept, execute_one, snapshot

    job = accept(body, False)
    execute_one(job)
    result = snapshot(job)
    if result["status"] != "complete":
        raise Refused(
            result.get("code", 409),
            result.get("error", "Invocation is pending. Retry this request ID."),
        )
    return {"result": result["result"]}


def operator_response(env, start_response):
    from operator_api import read

    try:
        expected = os.environ.get("WORKER_OPERATOR_TOKEN", "")
        executor_token = os.environ.get("WORKER_EXECUTOR_TOKEN", "")
        supplied = env.get("HTTP_AUTHORIZATION", "").encode()
        if len(expected) < 32 or expected == executor_token or not hmac.compare_digest(
            supplied, ("Bearer " + expected).encode()
        ):
            raise Refused(401, "Unauthorized.")
        result, status = read(env), 200
    except Refused as error:
        result, status = {"error": error.message}, error.status
    except ValueError:
        result, status = {"error": "Invalid operator request."}, 400
    except Exception:
        result, status = {"error": "Operator diagnostics unavailable."}, 503
    start_response(
        f"{status} {HTTPStatus(status).phrase}",
        [("Content-Type", "application/json"), ("Cache-Control", "no-store")],
    )
    return [encode(result)]


def application(env, start_response):
    if env["PATH_INFO"].startswith("/operator/"):
        return operator_response(env, start_response)
    started = time.perf_counter_ns()
    measured = None
    try:
        expected = os.environ.get("WORKER_EXECUTOR_TOKEN", "")
        if len(expected) < 32 or not hmac.compare_digest(
            env.get("HTTP_AUTHORIZATION", "").encode(), ("Bearer " + expected).encode()
        ):
            raise Refused(401, "Unauthorized.")
        if env["REQUEST_METHOD"] != "POST" or env["PATH_INFO"] not in (
            "/invoke",
            "/jobs",
            "/status",
            "/cancel",
            "/resume",
            "/authority",
            "/match",
            "/ruling",
            "/binding",
            "/profiles",
        ):
            raise Refused(404, "Unknown operation.")
        size = int(env.get("CONTENT_LENGTH") or 0)
        if not 0 < size <= 800000:
            raise Refused(413, "Invalid request size.")
        measured = env["PATH_INFO"]
        body = json.loads(env["wsgi.input"].read(size))
        if env["PATH_INFO"] == "/profiles":
            with closing(connect()) as db:
                enabled = [
                    r[0]
                    for r in db.execute(
                        "SELECT name FROM bindings WHERE scope=? AND release=?",
                        (body.get("scope"), body.get("release")),
                    )
                ]
                collections = [
                    r[0]
                    for r in db.execute(
                        "SELECT collection FROM write_grants WHERE scope=? AND release=?",
                        (body.get("scope"), body.get("release")),
                    )
                ]
                referee = db.execute(
                    "SELECT 1 FROM rule_grants WHERE scope=? AND release=?",
                    (body.get("scope"), body.get("release")),
                ).fetchone()
            result = {
                "profiles": sorted(profiles()),
                "enabled": enabled,
                "collections": collections,
                "referee": bool(referee and referee[0]),
            }
        elif env["PATH_INFO"] == "/binding":
            result = configure(body)
        elif env["PATH_INFO"] in ("/authority", "/match", "/ruling"):
            from referee import handle

            result = handle(env["PATH_INFO"], body)
        elif env["PATH_INFO"] == "/jobs":
            from jobs import accept

            result = {"result": {"jobId": accept(body, True)}}
        elif env["PATH_INFO"] in ("/status", "/cancel", "/resume"):
            from jobs import owned

            result = {
                "result": owned(
                    body, env["PATH_INFO"] == "/cancel", env["PATH_INFO"] == "/resume"
                )
            }
        else:
            result = invoke(body)
        status = 200
    except Refused as err:
        status, result = (
            err.status,
            {"error": err.message, **getattr(err, "detail", {})},
        )
    except (ValueError, KeyError, TypeError):
        status, result = 400, {"error": "Invalid executor input."}
    except Exception:
        status, result = 503, {"error": "Executor unavailable."}
    if measured:
        observe(measured, status, started)
    start_response(
        str(status) + " " + HTTPStatus(status).phrase,
        [("Content-Type", "application/json"), ("Cache-Control", "no-store")],
    )
    return [encode(result)]
