import base64
import json
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor

from wasmtime import wat2wasm
from authority import RpcError
import referee
import server


def mod(value):
    data = json.dumps(value).encode()
    escaped = "".join("\\" + format(b, "02x") for b in data)
    return bytes(
        wat2wasm(f'''(module (memory (export "memory") 1) (data (i32.const 0) "{escaped}")
      (func (export "alloc") (param i32) (result i32) i32.const 4096)
      (func (export "invoke") (param i32 i32) (result i64) i64.const {len(data)}))''')
    )


def cid(n):
    return "bafyrei" + format(n, "052b").replace("0", "a").replace("1", "b")


class Repo:
    did = "did:web:ref.example"

    def __init__(self):
        self.rows = {}
        self.rev = 1
        self.lock = threading.Lock()
        self.lose = False

    def head(self):
        return cid(self.rev)

    def record(self, c, k):
        return self.rows.get((c, k))

    def apply(self, commit, writes):
        with self.lock:
            if self.head() != commit:
                raise RpcError(400, {"error": "InvalidSwap"})
            self.rev += 1
            for i, w in enumerate(writes):
                c, k = w["collection"], w["rkey"]
                self.rows[c, k] = {
                    "uri": "at://" + self.did + "/" + c + "/" + k,
                    "value": w["value"],
                    "cid": cid(self.rev * 10 + i),
                }
            if self.lose:
                self.lose = False
                raise ConnectionError()


class RefereeTest(unittest.TestCase):
    def setUp(self):
        self.repo = Repo()
        self.module = mod({"state": {"owner": 1}, "events": ["accepted"]})

    def body(self, actor="did:web:a.example", req="player-request-0001", **changes):
        scope = "g/did:web:publisher.example/abc"
        value = {
            "kind": "create",
            "resource": "same-plot",
            "operation": "rule",
            "scope": scope,
            "release": cid(1),
            "requestId": req,
            "payload": "{}",
            **changes,
        }
        return {
            "scope": scope,
            "release": cid(1),
            "actor": actor,
            "operation": "rule",
            "build": "at://did:web:publisher.example/sg.com.holotype.game.build/abc",
            "moduleCid": "bafkrei" + "a" * 52,
            "module": base64.b64encode(self.module).decode(),
            "action": {
                "value": value,
                "uri": "at://" + actor + "/sg.com.holotype.game.action/" + req,
                "cid": cid(3 if actor.endswith("a.example") else 4),
            },
        }

    def test_contested_creation_and_redelivery(self):
        barrier = threading.Barrier(2)

        def decide(actor):
            body = self.body(actor)
            barrier.wait()
            try:
                return referee.decide(body, self.repo)
            except server.Refused as err:
                return err.status

        with ThreadPoolExecutor(2) as pool:
            outcomes = list(
                pool.map(decide, ["did:web:a.example", "did:web:b.example"])
            )
        self.assertIn(409, outcomes)
        receipt = next(r for r in outcomes if isinstance(r, dict))
        who = receipt["value"]["actor"]
        key = receipt["value"]["match"].split("/")[-1]
        self.assertEqual(referee.decide(self.body(who), self.repo), receipt)
        current = self.repo.record(referee.MATCH, key)
        action = self.body(
            "did:web:service.example",
            "service-request-0001",
            kind="transition",
            match=key,
            previous=current["cid"],
        )
        del action["action"]["value"]["resource"]
        self.repo.lose = True
        decision = referee.decide(action, self.repo)
        self.assertEqual(decision["value"]["sequence"], 1)
        referee.validate_rules.cache_clear()
        self.assertEqual(referee.decide(action, self.repo), decision)
        self.assertEqual(self.repo.rev, 3)

    def test_two_transitions_at_one_revision_and_unrelated_repo_write(self):
        created = referee.decide(self.body(), self.repo)
        key = created["value"]["match"].split("/")[-1]
        rev = self.repo.record(referee.MATCH, key)["cid"]

        def action(actor, req):
            body = self.body(actor, req, kind="transition", match=key, previous=rev)
            del body["action"]["value"]["resource"]
            return body

        first = action("did:web:a.example", "player-transition-01")
        second = action("did:web:b.example", "player-transition-02")
        original = self.repo.apply
        from unittest.mock import patch

        def unrelated(commit, writes):
            self.repo.rev += 1
            self.repo.apply = original
            raise RpcError(400, {"error": "InvalidSwap"})

        with patch.object(self.repo, "apply", side_effect=unrelated):
            receipt = referee.decide(first, self.repo)
        self.assertEqual(receipt["value"]["sequence"], 1)
        with self.assertRaises(server.Refused) as err:
            referee.decide(second, self.repo)
        self.assertEqual(err.exception.status, 409)
        self.assertEqual(
            err.exception.detail["latest"]["cid"],
            self.repo.record(referee.MATCH, key)["cid"],
        )

    def test_float_profile_is_rejected(self):
        from test_executor import ECHO

        module = wat2wasm(
            ECHO.replace(
                "local.get 1 i64.extend_i32_u",
                "f64.const 0 drop local.get 1 i64.extend_i32_u",
            )
        )
        with self.assertRaises(ValueError):
            referee.validate_rules(bytes(module))
