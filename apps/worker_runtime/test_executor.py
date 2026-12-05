import base64
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from cryptography.fernet import Fernet
from wasmtime import wat2wasm

import server
from executor import run

ECHO = """(module (memory (export "memory") 1)
  (func (export "alloc") (param i32) (result i32) i32.const 0)
  (func (export "invoke") (param i32 i32) (result i64) local.get 1 i64.extend_i32_u))"""
CALL = """(module (import "livefire" "call" (func $call (param i32 i32 i32 i32 i32 i32) (result i32)))
  (memory (export "memory") 1) (data (i32.const 0) "sample{}")
  (func (export "alloc") (param i32) (result i32) i32.const 8192)
  (func (export "invoke") (param i32 i32) (result i64)
    i64.const 4398046511104 i32.const 0 i32.const 6 i32.const 6 i32.const 2
    i32.const 1024 i32.const 2048 call $call i64.extend_i32_u i64.or))"""


class RuntimeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        profile = Path(tmp.name) / "profiles.json"
        profile.write_text(
            '{"test":{"url":"https://provider.example/invoke","resultField":"result"}}'
        )
        env = patch.dict(
            os.environ,
            WORKER_DATA=tmp.name,
            WORKER_PROFILES=str(profile),
            WORKER_ENCRYPTION_KEY=Fernet.generate_key().decode(),
        )
        env.start()
        self.addCleanup(env.stop)
        server.init_db()
        self.call = {
            "scope": "g/example/one",
            "release": "build-one",
            "actor": "did:web:player.example",
            "operation": "build",
            "requestId": "request-00000001",
            "input": {"id": 7},
            "capabilities": ["provider:sample"],
            "module": base64.b64encode(wat2wasm(CALL)).decode(),
        }
        self.binding = {
            **self.call,
            "binding": "sample",
            "profile": "test",
            "secret": "private-fixture-credential",
        }

    def test_secret_stays_with_host_and_retry_has_one_effect(self):
        server.configure(self.binding)

        def provider(profile, credential, data, key):
            self.assertEqual(credential, self.binding["secret"])
            self.assertEqual(data, {})
            return {"accepted": True}

        with patch.object(server, "provider_request", side_effect=provider) as service:
            first = server.invoke(self.call)
            self.assertEqual(first, {"result": {"accepted": True}})
            self.assertEqual(server.invoke(self.call), first)
            self.assertEqual(service.call_count, 1)
            with self.assertRaises(server.Refused) as err:
                server.invoke({**self.call, "input": {"id": 8}})
            self.assertEqual(err.exception.status, 409)
            for field in ["scope", "release"]:
                with self.assertRaises(server.Refused):
                    server.invoke({**self.call, field: "another"})
            server.configure({**self.binding, "secret": ""})
            with self.assertRaises(server.Refused):
                server.invoke({**self.call, "requestId": "another-request-id"})
            self.assertEqual(service.call_count, 1)
        with server.closing(server.connect()) as db:
            for row in db.iterdump():
                self.assertNotIn(self.binding["secret"], row)

    def test_fresh_instances_and_identity(self):
        for actor in ["did:web:a.example", "did:web:b.example", None]:
            result = run(wat2wasm(ECHO), "echo", actor, 42, None)
            self.assertEqual(result, {"operation": "echo", "actor": actor, "input": 42})

    def test_bounded_execution_and_no_ambient_imports(self):
        for module in [
            ECHO.replace("local.get 1 i64.extend_i32_u", "(loop $l br $l) i64.const 0"),
            ECHO.replace(
                "(module",
                '(module (import "wasi_snapshot_preview1" "random_get" (func))',
            ),
        ]:
            with self.assertRaises(Exception):
                run(wat2wasm(module), "echo", None, {}, None)


if __name__ == "__main__":
    unittest.main()
