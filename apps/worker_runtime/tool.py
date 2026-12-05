"""Local worker validation, preview, metrics, reconciliation and SQLite backups."""

import argparse
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import sys
import time

import jobs
import server
from executor import compiled, run
from referee import validate_rules


def backup(source, destination):
    # Refuse to overwrite any database or follow an existing destination.
    fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.close(fd)
    try:
        with (
            closing(
                sqlite3.connect(source.resolve().as_uri() + "?mode=ro", uri=True)
            ) as src,
            closing(sqlite3.connect(destination)) as dst,
        ):
            src.backup(dst)
            if dst.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                raise ValueError("Backup failed integrity check")
    except BaseException:
        destination.unlink(missing_ok=True)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="cmd", required=True)
    for cmd in ("validate", "preview"):
        sub = commands.add_parser(cmd)
        sub.add_argument("module", type=Path)
        sub.add_argument("--rules", action="store_true")
        if cmd == "preview":
            sub.add_argument("operation")
            sub.add_argument("--input", default="{}")
            sub.add_argument("--actor")
            sub.add_argument(
                "--bindings",
                type=Path,
                help="File of local fixture responses keyed by binding name",
            )
    for cmd in ("backup", "restore"):
        sub = commands.add_parser(cmd)
        sub.add_argument("source", type=Path)
        sub.add_argument("destination", type=Path)
    commands.add_parser("metrics")
    rec = commands.add_parser(
        "confirm-effect",
        help="Confirm an uncertain job using the provider's verified response",
    )
    rec.add_argument("job")
    rec.add_argument(
        "response", type=Path, help="JSON result returned by the authorized provider"
    )
    args = parser.parse_args()
    if args.cmd in ("backup", "restore"):
        backup(args.source, args.destination)
        return
    if args.cmd in ("validate", "preview"):
        if args.module.stat().st_size > 524288:
            raise ValueError("Module exceeds 512 KiB")
        module = args.module.read_bytes()
        compiled(module)
        if args.rules:
            validate_rules(module)
        if args.cmd == "preview":
            fixtures = json.loads(args.bindings.read_text()) if args.bindings else {}

            def call(name, _):
                if name not in fixtures:
                    raise ValueError("No local fixture for " + name)
                return fixtures[name]

            print(
                json.dumps(
                    run(
                        module, args.operation, args.actor, json.loads(args.input), call
                    )
                )
            )
        else:
            print("Valid worker ABI.")
        return
    with closing(server.connect()) as db, db:
        if args.cmd == "metrics":
            print(
                json.dumps(
                    {
                        "timings": [
                            dict(r)
                            for r in db.execute(
                                "SELECT day,label,status,samples,round(1.0*duration_us/1000/samples,3) AS mean_ms FROM runtime_metrics ORDER BY day,label,status"
                            )
                        ],
                        "jobs": dict(
                            db.execute(
                                "SELECT status,count(*) FROM jobs GROUP BY status"
                            )
                        ),
                        "hourlyProviderUnits": db.execute(
                            "SELECT coalesce(sum(units),0) FROM effects WHERE started>?",
                            (int(time.time()) - 3600,),
                        ).fetchone()[0],
                    }
                )
            )
        else:
            db.execute("BEGIN IMMEDIATE")
            job = db.execute(
                "SELECT step,dispatch_input FROM jobs WHERE id=? AND status='uncertain'",
                (args.job,),
            ).fetchone()
            if not job or not job["dispatch_input"]:
                raise ValueError("No uncertain effect to reconcile.")
            value = json.loads(args.response.read_text())
            if len(server.encode(value)) > 65536:
                raise ValueError("Response exceeds limit")
            if not db.execute(
                "UPDATE effects SET response=?,digest=? WHERE job=? AND step=? AND response IS NULL",
                (jobs.seal(value), job["dispatch_input"], args.job, job["step"]),
            ).rowcount:
                raise ValueError("No pending effect.")
            db.execute(
                "UPDATE jobs SET status='queued',error=NULL,code=NULL WHERE id=?",
                (args.job,),
            )


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, sqlite3.Error) as exc:
        sys.exit(str(exc))
