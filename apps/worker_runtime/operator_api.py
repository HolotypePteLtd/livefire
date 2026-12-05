"""Read-only diagnostics for operators of a single executor."""

from contextlib import closing
import re


def read(env):
    from server import Refused, connect

    if env["REQUEST_METHOD"] != "GET":
        raise Refused(405, "Use GET for operator diagnostics.")
    path = env["PATH_INFO"]
    with closing(connect()) as db:
        db.execute("PRAGMA query_only=ON")
        if path == "/operator/health":
            db.execute("SELECT count(*) FROM jobs WHERE status='queued'").fetchone()
            return {"database": "ready"}
        if path != "/operator/jobs":
            raise Refused(404, "Unknown operator command.")
        from urllib.parse import parse_qs

        query = parse_qs(env.get("QUERY_STRING", ""), max_num_fields=2)
        if any(len(values) != 1 for values in query.values()) or set(query) - {
            "scope",
            "status",
        }:
            raise Refused(400, "Invalid job filters.")
        scope = query.get("scope", [None])[0]
        status = query.get("status", [None])[0]
        if scope and (
            not re.fullmatch(r"[gb]/did:[A-Za-z0-9:._%-]+/[a-z0-9/]+", scope)
            or len(scope) > 320
        ):
            raise Refused(400, "Supply a Livefire game scope.")
        if status and status not in {
            "queued",
            "running",
            "paused",
            "failed",
            "complete",
            "cancelled",
            "uncertain",
        }:
            raise Refused(400, "Unknown job status.")
        filters, values = [], []
        if scope:
            filters.append("scope=?")
            values.append(scope)
        if status:
            filters.append("status=?")
            values.append(status)
        where = " WHERE " + " AND ".join(filters) if filters else ""
        rows = db.execute(
            "SELECT id,scope,release,status,step,created FROM jobs"
            + where
            + " ORDER BY created DESC, id DESC LIMIT 101",
            values,
        ).fetchall()
        return {"jobs": [dict(row) for row in rows[:100]], "truncated": len(rows) > 100}
