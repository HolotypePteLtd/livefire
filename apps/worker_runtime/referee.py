"""Public rulings. The only PDS writer is the scope's referee account."""

from contextlib import closing
from functools import lru_cache
import base64
import hashlib
import json
import os
import re
import subprocess
import time

import server
from authority import authority, RpcError, approved_collection
from executor import compiled, run

PREFIX = "sg.com.holotype.game."
MATCH, RECEIPT = PREFIX + "match", PREFIX + "receipt"
PROFILE = "integer-v1"
CID = re.compile(r"bafyre[i][a-z2-7]{52}")
KEY = re.compile(r"[A-Za-z0-9_-]{1,80}")


def canonical(value):
    # UTF-8 JSON with Unicode scalar key ordering, JS-safe integers, and no floats.
    def check(v, depth):
        if depth > 32:
            raise ValueError("Too deeply nested")
        if isinstance(v, list):
            for item in v:
                check(item, depth + 1)
        elif isinstance(v, dict):
            for item in v.values():
                check(item, depth + 1)
        elif type(v) is int:
            if abs(v) > 2**53 - 1:
                raise ValueError("Integer out of range")
        elif not (v is None or isinstance(v, (bool, str))):
            raise ValueError("Unsupported value")

    check(value, 0)
    result = json.dumps(
        value,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
        allow_nan=False,
    )
    if len(result.encode()) > 16384:
        raise ValueError("Payload exceeds limit")
    return result


@lru_cache(maxsize=8)
def validate_rules(module):
    if compiled(module).imports:
        raise ValueError("Rules may not import host functions.")
    validate = subprocess.run(
        [os.getenv("WORKER_RULES_VALIDATOR", "livefire-rules-profile")],
        input=module,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=4,
    )
    if validate.returncode:
        raise ValueError("Rules must use the integer-v1 profile.")


def write(kind, collection, key, value):
    return {
        "$type": "com.atproto.repo.applyWrites#" + kind,
        "collection": collection,
        "rkey": key,
        "value": value,
    }


def budget(scope, actor):
    now = int(time.time())
    with closing(server.connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM rulings_budget WHERE started<=?", (now - 3600,))
        total, personal = db.execute(
            "SELECT count(*),count(CASE WHEN actor=? THEN 1 END) FROM rulings_budget WHERE scope=?",
            (actor, scope),
        ).fetchone()
        if total >= int(os.getenv("WORKER_GAME_HOURLY", "600")) or personal >= int(
            os.getenv("WORKER_ACTOR_HOURLY", "100")
        ):
            raise server.Refused(429, "Referee budget exceeded.")
        db.execute("INSERT INTO rulings_budget VALUES(?,?,?)", (scope, actor, now))


def decide(body, repo):
    scope, release, actor, op = (
        body[k] for k in ("scope", "release", "actor", "operation")
    )
    action = body["action"]
    data = action["value"]
    create = data.get("kind") == "create"
    if (
        data.get("scope") != scope
        or data.get("release") != release
        or data.get("operation") != op
        or not KEY.fullmatch(data.get("requestId", ""))
    ):
        raise server.Refused(400, "Action is outside this game's scope.")
    if not action["uri"].startswith(
        "at://" + actor + "/" + PREFIX + "action/"
    ) or not CID.fullmatch(action["cid"]):
        raise server.Refused(403, "Action authorship mismatch.")
    if create:
        if "previous" in data:
            raise server.Refused(400, "A creation has no previous match.")
        resource = data.get("resource")
        if resource is not None and not KEY.fullmatch(resource):
            raise server.Refused(400, "Invalid resource key.")
        match = server.fingerprint(
            [scope, "resource", resource]
            if resource
            else [scope, "create", actor, data["requestId"]]
        )
        if "match" in data:
            raise server.Refused(
                400, "A creation may declare a resource, not an existing match."
            )
    else:
        match = data["match"]
        if (
            data.get("kind") != "transition"
            or not re.fullmatch("[a-f0-9]{64}", match)
            or not CID.fullmatch(data.get("previous", ""))
        ):
            raise server.Refused(400, "Invalid match revision.")
    inp = canonical(json.loads(data["payload"]))
    ref = {"uri": action["uri"], "cid": action["cid"]}
    receipt = server.fingerprint([scope, match, actor, data["requestId"]])
    module = base64.b64decode(body["module"], validate=True)
    validate_rules(module)
    rules = hashlib.sha256(module).hexdigest()
    uri = "at://" + repo.did + "/" + MATCH + "/" + match
    for retry in range(4):
        head = repo.head()
        previous = repo.record(RECEIPT, receipt)
        if previous:
            if previous["value"]["action"] != ref:
                raise server.Refused(
                    409, "Request ID already decided for another action."
                )
            return previous
        prior = repo.record(MATCH, match)
        if (create and prior) or (
            not create and (not prior or data["previous"] != prior["cid"])
        ):
            # A concurrent delivery may just have committed this same action.
            duplicate = repo.record(RECEIPT, receipt)
            if duplicate and duplicate["value"]["action"] == ref:
                return duplicate
            err = server.Refused(409, "Match revision changed.")
            err.detail = {
                "latest": {"uri": uri, "cid": prior["cid"]} if prior else None
            }
            raise err
        old = prior["value"] if prior else None
        if old and (
            old["release"] != release
            or old["moduleHash"] != rules
            or old["build"] != body["build"]
            or old["scope"] != scope
            or old["status"] == "closed"
        ):
            raise server.Refused(409, "Match closed or pinned to another release.")
        payload = {
            "kind": data["kind"],
            "resource": data.get("resource") if create else old.get("resource"),
            "state": json.loads(old["state"]) if old else None,
            "payload": json.loads(inp),
        }
        # Canonicalize before handing input to Wasm, including map ordering.
        try:
            out = run(
                module,
                op,
                actor,
                json.loads(json.dumps(payload, ensure_ascii=False, sort_keys=True)),
                None,
            )
        except Exception:
            raise server.Refused(422, "Referee execution failed.") from None
        if not isinstance(out, dict):
            raise server.Refused(422, "Invalid referee decision.")
        if "reject" in out:
            if not isinstance(out["reject"], str) or len(out["reject"]) > 256:
                raise server.Refused(422, "Invalid rejection.")
            err = server.Refused(409, out["reject"])
            err.detail = {"evaluated": prior["cid"] if prior else None}
            raise err
        if (
            "state" not in out
            or not isinstance(out.get("events", []), list)
            or len(out.get("events", [])) > 64
            or out.get("status", "active") not in ("active", "paused", "closed")
        ):
            raise server.Refused(422, "Invalid referee output.")
        state = canonical(out["state"])
        seq = old["sequence"] + 1 if old else 0
        common = {
            "scope": scope,
            "release": release,
            "moduleHash": rules,
            "moduleCid": body["moduleCid"],
            "build": body["build"],
            "abi": 1,
            "sequence": seq,
            "referee": repo.did,
            "profile": PROFILE,
        }
        rec = {
            "$type": RECEIPT,
            **common,
            "match": uri,
            "action": ref,
            "actor": actor,
            "input": inp,
            "operation": op,
            "stateHash": hashlib.sha256(state.encode()).hexdigest(),
            "kind": data["kind"],
            "checkpoint": state,
            "events": canonical(out.get("events", [])),
            "status": out.get("status", "active"),
        }
        if old:
            rec.update(previous=prior["cid"], previousReceipt=old["receipt"])
        rec_uri = "at://" + repo.did + "/" + RECEIPT + "/" + receipt
        next_state = {
            "$type": MATCH,
            **common,
            "state": state,
            "status": out.get("status", "active"),
            "receipt": rec_uri,
        }
        resource = payload["resource"]
        if resource:
            next_state["resource"] = resource
        try:
            repo.apply(
                head,
                [
                    write("create", RECEIPT, receipt, rec),
                    write("update" if old else "create", MATCH, match, next_state),
                ],
            )
        except (RpcError, ConnectionError, TimeoutError) as exc:
            found = repo.record(RECEIPT, receipt)
            if found and found["value"]["action"] == ref:
                return found
            if isinstance(exc, RpcError) and exc.code in (
                "InvalidSwap",
                "RecordAlreadyExists",
            ):
                continue
            raise server.Refused(
                503, "PDS did not confirm the ruling. Redeliver the same action."
            ) from None
        found = repo.record(RECEIPT, receipt)
        if found and found["value"]["action"] == ref:
            return found
        raise server.Refused(503, "Receipt unavailable. Redeliver the same action.")
    raise server.Refused(409, "Repository is busy. Redeliver this action.")


def handle(path, body):
    if path == "/authority":
        collections = body.get("collections", [])
        if (
            not isinstance(collections, list)
            or len(collections) > 256
            or not all(approved_collection(n) for n in collections)
        ):
            raise server.Refused(400, "Invalid public collection grant.")
        if body.get("rules") and not body.get("revoke"):
            try:
                validate_rules(base64.b64decode(body["module"], validate=True))
            except ValueError:
                raise server.Refused(
                    422, "Rules failed integer-profile validation."
                ) from None
        did = authority(body["scope"], True).did
        with closing(server.connect()) as db, db:
            identity = (body["scope"], body["release"])
            db.execute("DELETE FROM rule_grants WHERE scope=? AND release=?", identity)
            if body.get("rules") and not body.get("revoke"):
                db.execute("INSERT INTO rule_grants VALUES(?,?)", identity)
            db.execute(
                "DELETE FROM write_grants WHERE scope=? AND release=?",
                (body["scope"], body["release"]),
            )
            if not body.get("revoke"):
                db.executemany(
                    "INSERT INTO write_grants VALUES(?,?,?)",
                    [
                        (body["scope"], body["release"], name)
                        for name in set(collections)
                    ],
                )
        return {"result": {"did": did}}
    if path == "/match":
        repo = authority(body["scope"], read_only=True)
        key = body["match"]
        if not re.fullmatch("[0-9a-f]{64}", key):
            raise server.Refused(400, "Invalid match key.")
        row = repo.record(MATCH, key)
        if not row or row["value"].get("scope") != body["scope"]:
            raise server.Refused(404, "Unknown match.")
        return {"result": row}
    with closing(server.connect()) as db:
        if not db.execute(
            "SELECT 1 FROM rule_grants WHERE scope=? AND release=?",
            (body["scope"], body["release"]),
        ).fetchone():
            raise server.Refused(
                403, "The publisher has not approved rules for this release."
            )
    budget(body["scope"], body["actor"])
    return {"result": decide(body, authority(body["scope"]))}
