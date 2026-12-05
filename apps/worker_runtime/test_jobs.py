import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

from wasmtime import wat2wasm
import jobs
import server
import tool
import test_executor


# A real module inspects the checkpoint in the host input. Its first step
# yields, and its next fresh instance returns the saved marker.
def step_module(command="checkpoint"):
    checkpoint = json.dumps(
        {"$livefire": command, "state": "SAVED_MARKER"}, separators=(",", ":")
    )
    result = '{"done":true}'

    def data(s):
        return "".join("\\" + format(b, "02x") for b in s.encode())

    return wat2wasm(f'''(module (memory (export "memory") 1)
      (data (i32.const 0) "{data(checkpoint)}") (data (i32.const 256) "{data(result)}")
      (func (export "alloc") (param i32) (result i32) i32.const 4096)
      (func (export "invoke") (param $p i32) (param $n i32) (result i64)
        (block $end (loop $loop
          local.get $n i32.eqz br_if $end
          local.get $p i32.load8_u i32.const 83 i32.eq
          if i64.const {(256 << 32) + len(result)} return end
          local.get $p i32.const 1 i32.add local.set $p
          local.get $n i32.const 1 i32.sub local.set $n br $loop))
        i64.const {len(checkpoint)}))''')


class JobTest(unittest.TestCase):
    setUp = test_executor.RuntimeTest.setUp

    def test_checkpoint_backup_restore_and_cancel(self):
        body = {
            **self.call,
            "module": base64.b64encode(step_module()).decode(),
            "capabilities": [],
        }
        key = jobs.accept(body, True)
        self.assertTrue(jobs.execute_one(key))
        self.assertEqual(jobs.snapshot(key)["step"], 1)
        root = Path(os.environ["WORKER_DATA"])
        (root / "restored").mkdir()
        tool.backup(root / "workers.sqlite3", root / "backup")
        tool.backup(root / "backup", root / "restored/workers.sqlite3")
        with patch.dict(os.environ, WORKER_DATA=str(root / "restored")):
            self.assertEqual(jobs.accept(body, True), key)
            subprocess.run(
                [
                    sys.executable,
                    "-c",
                    "import jobs,sys; assert jobs.execute_one(sys.argv[1])",
                    key,
                ],
                cwd=Path(__file__).parent,
                check=True,
            )
            self.assertEqual(jobs.snapshot(key)["result"], {"done": True})
            owner = {**body, "jobId": key}
            with self.assertRaises(server.Refused):
                jobs.owned({**owner, "actor": "another"}, False)
            with self.assertRaises(server.Refused):
                jobs.owned({**owner, "scope": "another"}, False)
        self.assertEqual(
            jobs.owned({**body, "jobId": key}, True)["status"], "cancelled"
        )
        self.assertFalse(jobs.execute_one(key))

    def test_pause_and_resume_requires_owner_and_expected_step(self):
        body = {**self.call, "module": base64.b64encode(step_module("pause")).decode()}
        key = jobs.accept(body, True)
        jobs.execute_one(key)
        self.assertEqual(jobs.snapshot(key)["status"], "paused")
        self.assertFalse(jobs.execute_one(key))
        control = {**body, "jobId": key, "step": 1}
        with self.assertRaises(server.Refused):
            jobs.owned({**control, "actor": "other"}, resume=True)
        with self.assertRaises(server.Refused):
            jobs.owned({**control, "step": 2}, resume=True)
        self.assertEqual(jobs.owned(control, resume=True)["status"], "queued")
        jobs.execute_one(key)
        self.assertEqual(jobs.owned(control, resume=True)["result"], {"done": True})

    def test_unknown_paid_effect_never_silently_repeats(self):
        server.configure(self.binding)
        key = jobs.accept(self.call, True)
        with patch.object(
            server, "provider_request", side_effect=SystemExit
        ) as provider:
            with self.assertRaises(SystemExit):
                jobs.execute_one(key)
            with server.closing(server.connect()) as db, db:
                db.execute("UPDATE jobs SET lease=0 WHERE id=?", (key,))
            jobs.execute_one(key)
            self.assertEqual(jobs.snapshot(key)["status"], "uncertain")
            self.assertEqual(provider.call_count, 1)

    def test_verified_idempotent_profile_recovers_same_request_key(self):
        path = Path(os.environ["WORKER_PROFILES"])
        profiles = json.loads(path.read_text())
        profiles["test"]["idempotent"] = True
        path.write_text(json.dumps(profiles))
        server.configure(self.binding)
        key = jobs.accept(self.call, True)
        with patch.object(
            server, "provider_request", side_effect=[SystemExit(), {"ok": True}]
        ) as provider:
            with self.assertRaises(SystemExit):
                jobs.execute_one(key)
            with server.closing(server.connect()) as db, db:
                db.execute("UPDATE jobs SET lease=0 WHERE id=?", (key,))
            jobs.execute_one(key)
            self.assertEqual(provider.call_args_list[0], provider.call_args_list[1])
            self.assertEqual(jobs.snapshot(key)["result"], {"ok": True})

    def test_cas_state_atomic_replay_and_scope(self):
        def execute(request, scope, actor, name, arg):
            from test_executor import ECHO

            body = {
                **self.call,
                "actor": actor,
                "scope": scope,
                "capabilities": [name],
                "requestId": request,
                "module": base64.b64encode(wat2wasm(ECHO)).decode(),
            }
            key = jobs.accept(body, True)
            with patch.object(
                jobs, "run", side_effect=lambda m, o, a, p, call, c: call(name, arg)
            ):
                jobs.execute_one(key)
            return jobs.snapshot(key)

        setarg = {"key": "draft", "version": 0, "value": {"v": 7}}
        result = execute(
            "state-request-0001", "world", "did:one", "state.write", setarg
        )
        self.assertEqual(result["result"], {"version": 1})
        self.assertEqual(
            execute("state-request-0002", "world", "did:one", "state.write", setarg)[
                "code"
            ],
            409,
        )
        self.assertEqual(
            execute(
                "state-request-0003", "world", "did:one", "state.read", {"key": "draft"}
            )["result"]["value"],
            {"v": 7},
        )
        for scope, actor in [("world", "did:two"), ("preview", "did:one")]:
            self.assertIsNone(
                execute(
                    "state-request-0003", scope, actor, "state.read", {"key": "draft"}
                )["result"]["value"]
            )
