"""Private HTTP transport for persistent room workers."""

import base64
import hmac
from http import HTTPStatus
import json
import os
import re

from executor import encode
from simulation import RoomError, Simulations, compile_room


simulations = Simulations()
simulations.start()


def parse_room(body):
    for key, limit in (("scope", 400), ("publisher", 261), ("actor", 261)):
        if not isinstance(body.get(key), str) or not 0 < len(body[key]) <= limit:
            raise RoomError(400, "Invalid room identity.")
    for key, pattern in (("release", r"bafyre[a-z2-7]{53}"), ("room", r"[0-9a-f]{64}")):
        if not isinstance(body.get(key), str) or not re.fullmatch(pattern, body[key]):
            raise RoomError(400, "Invalid room release or invitation.")
    for key, maximum in (("capacity", 8), ("tickHz", 30), ("lifetime", 1800)):
        if type(body.get(key)) is not int or not 1 <= body[key] <= maximum:
            raise RoomError(400, "Invalid room policy.")
    return (
        (body["publisher"], body["scope"], body["release"], body["room"]),
        body["actor"],
        base64.b64decode(body["module"], validate=True),
        body["tickHz"],
        body["capacity"],
        body["lifetime"],
    )


def application(environ, respond):
    try:
        secret = os.environ.get("WORKER_EXECUTOR_TOKEN", "")
        presented = environ.get("HTTP_AUTHORIZATION", "").encode()
        if len(secret) < 32 or not hmac.compare_digest(
            presented, ("Bearer " + secret).encode()
        ):
            raise RoomError(401, "Unauthorized.")
        path = environ["PATH_INFO"]
        if environ["REQUEST_METHOD"] != "POST" or path not in (
            "/validate",
            "/join",
            "/input",
            "/stream",
            "/leave",
        ):
            raise RoomError(404, "Unknown room operation.")
        length = int(environ.get("CONTENT_LENGTH") or 0)
        if not 0 < length <= (710000 if path in ("/join", "/validate") else 8192):
            raise RoomError(413, "Invalid room request size.")
        body = json.loads(environ["wsgi.input"].read(length))
        if not isinstance(body, dict):
            raise RoomError(400, "Invalid room request.")
        if path == "/validate":
            try:
                compile_room(base64.b64decode(body["module"], validate=True))
            except Exception as error:
                raise RoomError(422, "The room worker could not compile.") from error
            result = {"ok": True}
        elif path == "/join":
            result = simulations.join(*parse_room(body))
        else:
            token = body.get("ticket")
            if not isinstance(token, str) or not re.fullmatch(r"[0-9a-f]{64}", token):
                raise RoomError(400, "Invalid room ticket.")
            if path == "/stream":
                stream = simulations.open_stream(token)
                respond(
                    "200 OK",
                    [
                        ("Content-Type", "application/x-ndjson"),
                        ("Cache-Control", "no-store, no-transform"),
                        ("X-Accel-Buffering", "no"),
                    ],
                )
                return stream
            if path == "/input":
                simulations.input(token, body["input"])
            else:
                simulations.leave(token)
            result = {"ok": True}
        status = 200
    except (ValueError, TypeError, KeyError):
        status, result = 400, {"error": "Invalid room request."}
    except RoomError as error:
        status, result = error.status, {"error": str(error)}
    respond(
        f"{status} {HTTPStatus(status).phrase}",
        [
            ("Content-Type", "application/json"),
            ("Cache-Control", "no-store"),
        ],
    )
    return [encode(result)]
