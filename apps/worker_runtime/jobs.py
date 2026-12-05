"""SQLite queue for release-pinned worker steps and their side effects."""

from contextlib import closing
import base64
import hashlib
import json
import os
import re
import secrets
import time

import server
from executor import compiled, encode, run

schema = """
CREATE TABLE IF NOT EXISTS jobs(
 id TEXT PRIMARY KEY, scope TEXT NOT NULL, release TEXT NOT NULL, actor TEXT NOT NULL,
 digest TEXT NOT NULL, created INTEGER NOT NULL, asynchronous INTEGER NOT NULL,
 status TEXT NOT NULL DEFAULT 'queued', step INTEGER NOT NULL DEFAULT 0,
 lease INTEGER NOT NULL DEFAULT 0, fence TEXT, cancel INTEGER NOT NULL DEFAULT 0,
 module TEXT NOT NULL, dispatch_input TEXT, args BLOB, checkpoint BLOB, result BLOB, code INTEGER, error TEXT);
CREATE INDEX IF NOT EXISTS jobs_ready ON jobs(status,lease,created);
CREATE INDEX IF NOT EXISTS jobs_budget ON jobs(scope,created,actor);
CREATE TABLE IF NOT EXISTS modules(digest TEXT PRIMARY KEY, wasm BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS effects(job TEXT NOT NULL, step INTEGER NOT NULL, scope TEXT NOT NULL,
 started INTEGER NOT NULL, units INTEGER NOT NULL, digest TEXT NOT NULL, response BLOB,
 PRIMARY KEY(job,step));
CREATE INDEX IF NOT EXISTS effects_budget ON effects(scope,started);
CREATE TABLE IF NOT EXISTS private_state(scope TEXT, actor TEXT, name TEXT, version INTEGER,
 value BLOB, PRIMARY KEY(scope,actor,name));
"""
TERMINAL = ("complete", "failed", "cancelled", "uncertain")
LEASE = 45
LIFETIME = 86400


def seal(value):
    return server.box().encrypt(encode(value))


def unseal(value):
    return json.loads(server.box().decrypt(value))


def accept(body, asynchronous):
    scope, release, actor = body["scope"], body["release"], body["actor"] or ""
    if asynchronous and not actor:
        raise server.Refused(401, "Sign in to start a durable job.")
    if not re.fullmatch(r"[\w-]{16,80}", body["requestId"], flags=re.ASCII):
        raise server.Refused(400, "Invalid request ID.")
    module = base64.b64decode(body["module"], validate=True)
    if not 8 <= len(module) <= 524288:
        raise server.Refused(413, "Worker exceeds module limit.")
    args = {k: body[k] for k in ("operation", "input", "capabilities")}
    if len(encode(args)) > 32768:
        raise server.Refused(413, "Worker input exceeds limit.")
    mod = hashlib.sha256(module).hexdigest()
    digest = server.fingerprint([mod, args, asynchronous])
    key = server.fingerprint([scope, release, actor, body["requestId"]])
    now = int(time.time())
    with closing(server.connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT digest FROM jobs WHERE id=?", (key,)).fetchone()
        if row:
            if digest != row[0]:
                raise server.Refused(
                    409, "Request ID already used with different input."
                )
            return key
        counts = db.execute(
            "SELECT count(*),count(CASE WHEN actor=? THEN 1 END) FROM jobs WHERE scope=? AND created>?",
            (actor, scope, now - 3600),
        ).fetchone()
        if counts[0] >= int(os.getenv("WORKER_GAME_HOURLY", "600")) or counts[1] >= int(
            os.getenv("WORKER_ACTOR_HOURLY", "100")
        ):
            raise server.Refused(429, "Worker invocation budget exceeded.")
        db.execute("INSERT OR IGNORE INTO modules VALUES(?,?)", (mod, module))
        db.execute(
            "INSERT INTO jobs(id,scope,release,actor,digest,created,asynchronous,module,args) VALUES(?,?,?,?,?,?,?,?,?)",
            (
                key,
                scope,
                release,
                actor,
                digest,
                now,
                int(asynchronous),
                mod,
                seal(args),
            ),
        )
    return key


def snapshot(key):
    with closing(server.connect()) as db:
        row = db.execute("SELECT * FROM jobs WHERE id=?", (key,)).fetchone()
        effects = db.execute(
            "SELECT count(response),count(*)-count(response) FROM effects WHERE job=?",
            (key,),
        ).fetchone()
    if not row:
        raise server.Refused(404, "Unknown job.")
    result = {
        "jobId": key,
        "status": row["status"],
        "step": row["step"],
        "release": row["release"],
        "confirmedEffects": effects[0],
        "unconfirmedEffects": effects[1],
        "cancelRequested": bool(row["cancel"]),
    }
    if row["result"] is not None:
        result["result"] = unseal(row["result"])
    if row["error"]:
        result.update(error=row["error"], code=row["code"])
    return result


def owned(body, cancel=False, resume=False):
    if not body.get("actor"):
        raise server.Refused(401, "Sign in to view jobs.")
    key = body["jobId"]
    with closing(server.connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute(
            "SELECT status,step,created FROM jobs WHERE id=? AND scope=? AND actor=?",
            (key, body["scope"], body["actor"]),
        ).fetchone()
        if not row:
            raise server.Refused(404, "Unknown job.")
        if resume:
            if type(body.get("step")) is not int or body["step"] < 1:
                raise server.Refused(400, "Supply the paused step number.")
            if row["step"] == body["step"] and row["status"] == "paused":
                if int(time.time()) - row["created"] >= LIFETIME:
                    db.execute(
                        "UPDATE jobs SET status='failed',code=410,error='Job expired.' WHERE id=?",
                        (key,),
                    )
                else:
                    db.execute("UPDATE jobs SET status='queued' WHERE id=?", (key,))
            elif row["step"] < body["step"]:
                raise server.Refused(409, "Job has not reached that step.")
        if cancel and row[0] not in TERMINAL:
            db.execute(
                "UPDATE jobs SET cancel=1,status=CASE WHEN status IN ('queued','paused') THEN 'cancelled' ELSE status END WHERE id=?",
                (key,),
            )
    return snapshot(key)


def guard(db, row, check_cancel=True):
    live = db.execute(
        "SELECT fence,cancel,lease FROM jobs WHERE id=?", (row["id"],)
    ).fetchone()
    if live["fence"] != row["fence"] or live["lease"] <= time.time():
        raise server.Refused(409, "Execution lease expired.")
    if check_cancel and live["cancel"]:
        raise server.Refused(409, "Cancelled.")


def host_call(row, args, name, arg):
    cap = args["capabilities"]
    state = name in ("state.read", "state.write")
    capability = (
        name if state or name.startswith("repo.create:") else "provider:" + name
    )
    if capability not in cap:
        raise server.Refused(403, "Operation has no grant for this host call.")
    job, step, scope, actor = row["id"], row["step"], row["scope"], row["actor"]
    now = int(time.time())
    with closing(server.connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        guard(db, row)
        previous = db.execute(
            "SELECT * FROM effects WHERE job=? AND step=?", (job, step)
        ).fetchone()
        digest = server.fingerprint([name, arg])
        if previous and previous["response"] is not None:
            if previous["digest"] != digest:
                raise server.Refused(409, "Replay changed an accepted effect.")
            return unseal(previous["response"])
        if state:
            if (
                not actor
                or not isinstance(arg, dict)
                or not re.fullmatch(
                    r"[a-zA-Z0-9_-]{1,64}",
                    arg.get("key", "") if isinstance(arg.get("key"), str) else "",
                )
            ):
                raise server.Refused(
                    400, "Private state needs a signed-in actor and a key."
                )
            field = (scope, actor, arg["key"])
            current = db.execute(
                "SELECT version,value FROM private_state WHERE scope=? AND actor=? AND name=?",
                field,
            ).fetchone()
            version = current["version"] if current else 0
            if name == "state.write":
                if type(arg.get("version")) is not int or arg["version"] != version:
                    raise server.Refused(409, "Private state version changed.")
                if len(encode(arg["value"])) > 16384:
                    raise server.Refused(413, "Private value exceeds 16 KiB.")
                if (
                    not current
                    and db.execute(
                        "SELECT count(*) FROM private_state WHERE scope=? AND actor=?",
                        field[:2],
                    ).fetchone()[0]
                    >= 128
                ):
                    raise server.Refused(429, "Private state is full.")
                version += 1
                db.execute(
                    "INSERT OR REPLACE INTO private_state VALUES(?,?,?,?,?)",
                    (*field, version, seal(arg["value"])),
                )
                result = {"version": version}
            else:
                result = {
                    "version": version,
                    "value": unseal(current["value"]) if current else None,
                }
            db.execute(
                "INSERT INTO effects VALUES(?,?,?,?,?,?,?)",
                (job, step, scope, now, 0, digest, seal(result)),
            )
            return result
        public_write = name.startswith("repo.create:")
        if public_write:
            if previous and previous["digest"] != digest:
                raise server.Refused(409, "Replay input changed.")
            if not previous:
                from authority import approved_collection

                if (
                    not actor
                    or not approved_collection(name[12:])
                    or not db.execute(
                        "SELECT 1 FROM write_grants WHERE scope=? AND release=? AND collection=?",
                        (scope, row["release"], name[12:]),
                    ).fetchone()
                ):
                    raise server.Refused(
                        403, "Public repository write is not approved."
                    )
                db.execute("UPDATE jobs SET dispatch_input=? WHERE id=?", (digest, job))
                db.execute(
                    "INSERT INTO effects VALUES(?,?,?,?,?,?,NULL)",
                    (job, step, scope, now, 0, digest),
                )
        else:
            grant = db.execute(
                "SELECT * FROM bindings WHERE scope=? AND release=? AND name=?",
                (scope, row["release"], name),
            ).fetchone()
            profile = server.profiles().get(grant["profile"]) if grant else None
            if previous:
                # A killed request may already have charged the account. Never
                # replay it with a rotated key, another profile, or a new destination.
                if not profile or not profile.get("idempotent") or not grant:
                    raise server.Refused(502, "Provider outcome unconfirmed.")
            if not profile:
                raise server.Refused(403, "Provider binding unavailable.")
            credential = server.box().decrypt(grant["credential"]).decode()
            # Protect the credential fingerprint from offline dictionary attacks.
            import hmac

            binding = hmac.digest(
                os.environ["WORKER_ENCRYPTION_KEY"].encode(),
                credential.encode(),
                "sha256",
            ).hex()
            dispatch_digest = server.fingerprint([digest, profile, binding])
            if previous and previous["digest"] != dispatch_digest:
                raise server.Refused(502, "Provider outcome unconfirmed.")
            if not previous:
                units = profile.get("units", 1)
                if type(units) is not int or units < 1:
                    raise server.Refused(503, "Invalid provider pricing.")
                used = db.execute(
                    "SELECT coalesce(sum(units),0) FROM effects WHERE scope=? AND started>?",
                    (scope, now - 3600),
                ).fetchone()[0]
                if used + units > int(os.getenv("WORKER_PROVIDER_UNITS_HOURLY", "600")):
                    raise server.Refused(429, "Game provider budget exhausted.")
                db.execute("UPDATE jobs SET dispatch_input=? WHERE id=?", (digest, job))
                db.execute(
                    "INSERT INTO effects VALUES(?,?,?,?,?,?,NULL)",
                    (job, step, scope, now, units, dispatch_digest),
                )
    if public_write:
        from authority import create_scoped_record

        result = create_scoped_record(row, name, arg)
    else:
        result = server.provider_request(
            profile, credential, arg, server.fingerprint([job, step])
        )
    with closing(server.connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        guard(db, row, False)
        # Once confirmed, replay needs only the original operation and input.
        db.execute(
            "UPDATE effects SET response=?,digest=? WHERE job=? AND step=?",
            (seal(result), digest, job, step),
        )
    return result


def execute_one(key=None):
    now = int(time.time())
    with closing(server.connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute(
            """SELECT * FROM jobs WHERE (status='queued' OR (status='running' AND lease<=?))
          AND (? IS NOT NULL OR asynchronous OR status='running' OR created<?) AND (? IS NULL OR id=?) ORDER BY created,step,id LIMIT 1""",
            (now, key, now - LEASE, key, key),
        ).fetchone()
        if not row:
            return False
        row = dict(row)
        row["fence"] = secrets.token_hex(16)
        db.execute(
            "UPDATE jobs SET status='running',lease=?,fence=? WHERE id=?",
            (now + LEASE, row["fence"], row["id"]),
        )
        module = db.execute(
            "SELECT wasm FROM modules WHERE digest=?", (row["module"],)
        ).fetchone()[0]
    status, code, error, result, checkpoint = "complete", 200, None, None, None
    step = row["step"]
    started = time.perf_counter_ns()
    misses = compiled.cache_info().misses
    try:
        if row["cancel"]:
            raise server.Refused(409, "Cancelled.")
        if now - row["created"] >= LIFETIME or step >= 128:
            raise server.Refused(429, "Job execution limit reached.")
        args = unseal(row["args"])
        context = (
            {
                "job": {
                    "step": step,
                    "checkpoint": unseal(row["checkpoint"])
                    if row["checkpoint"]
                    else None,
                }
            }
            if row["asynchronous"]
            else None
        )
        value = run(
            module,
            args["operation"],
            row["actor"] or None,
            args["input"],
            lambda n, a: host_call(row, args, n, a),
            context,
        )
        if len(encode(value)) > 65536:
            raise ValueError("Result too large")
        if (
            row["asynchronous"]
            and isinstance(value, dict)
            and value.get("$livefire") in ("checkpoint", "pause")
        ):
            if (
                set(value) != {"$livefire", "state"}
                or len(encode(value["state"])) > 16384
            ):
                raise ValueError("Invalid checkpoint")
            checkpoint = seal(value["state"])
            status = "paused" if value["$livefire"] == "pause" else "queued"
        else:
            result = seal(value)
    except server.Refused as err:
        status, code, error = "failed", err.status, err.message
    except Exception:
        status, code, error = "failed", 422, "Worker execution failed."
    with closing(server.connect()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        live = db.execute(
            "SELECT cancel,fence FROM jobs WHERE id=?", (row["id"],)
        ).fetchone()
        if live["fence"] != row["fence"]:
            return True
        pending = db.execute(
            "SELECT 1 FROM effects WHERE job=? AND response IS NULL", (row["id"],)
        ).fetchone()
        if pending:
            status, code, error = (
                "uncertain",
                502,
                "Provider outcome unconfirmed. Reconcile with the provider before starting new work.",
            )
        elif live["cancel"]:
            status, code, error, result = "cancelled", 409, "Cancelled.", None
        db.execute(
            """UPDATE jobs SET status=?,lease=0,fence=NULL,step=?,checkpoint=coalesce(?,checkpoint),
           result=?,code=?,error=? WHERE id=?""",
            (
                status,
                step + int(status in ("queued", "paused")),
                checkpoint,
                result,
                code,
                error,
                row["id"],
            ),
        )
    server.observe(
        "step.cold" if compiled.cache_info().misses > misses else "step.warm",
        code,
        started,
    )
    return True


if __name__ == "__main__":
    import signal

    server.init_db()
    while True:
        signal.alarm(35)
        did_work = execute_one()
        signal.alarm(0)
        if not did_work:
            time.sleep(0.5)
