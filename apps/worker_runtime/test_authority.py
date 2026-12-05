import base64
import json
import os
import unittest
from unittest.mock import patch

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, utils
import authority
import jobs
import referee
import test_executor


class AuthorityTest(unittest.TestCase):
    setUp = test_executor.RuntimeTest.setUp

    def test_provision_restore_and_scoped_repository_write(self):
        pds = "https://pds.operator.example"
        node = "https://node.operator.example"
        did = "did:plc:" + "a" * 24
        last_key = None
        records = {}
        calls = []

        def decode(s):
            return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))

        def rpc(origin, path, data=None, token=None):
            nonlocal last_key
            calls.append(path.split("?")[0])
            if path == "/ident/device-account":
                last_key = data["rotationPubJwk"]
            elif path.startswith("/ident/nonce?"):
                return {"nonce": "challenge"}
            elif path == "/ident/recover":
                header, payload, signature = data["assertion"].split(".")
                self.assertEqual(json.loads(decode(payload))["nonce"], "challenge")

                def to_num(field):
                    return int.from_bytes(decode(last_key[field]), "big")

                pub = ec.EllipticCurvePublicNumbers(
                    to_num("x"), to_num("y"), ec.SECP256R1()
                ).public_key()
                raw = decode(signature)
                pub.verify(
                    utils.encode_dss_signature(
                        int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big")
                    ),
                    (header + "." + payload).encode(),
                    ec.ECDSA(hashes.SHA256()),
                )
            elif path.startswith("/xrpc/com.atproto.repo.getRecord?"):
                from urllib.parse import parse_qs, urlsplit

                key = parse_qs(urlsplit(path).query)["rkey"][0]
                if key not in records:
                    raise authority.RpcError(400, {"error": "RecordNotFound"})
                return records[key]
            elif path.endswith("createRecord"):
                self.assertEqual(token, "fixture-token")
                self.assertEqual(data["repo"], did)
                key = data["rkey"]
                records[key] = {
                    "value": data["record"],
                    "uri": "at://" + did + "/" + data["collection"] + "/" + key,
                    "cid": "bafyrei" + "a" * 52,
                }
                raise ConnectionError("response lost")
            else:
                self.fail(path)
            return {"did": did, "pdsUrl": pds, "accessJwt": "fixture-token"}

        with (
            patch.dict(
                os.environ, WORKER_AUTHORITY_PDS=pds, WORKER_AUTHORITY_NODE=node
            ),
            patch.object(authority, "rpc", side_effect=rpc),
        ):
            grant = {
                "scope": "g/owner/game",
                "release": "release",
                "collections": ["com.example.object"],
            }
            self.assertEqual(referee.handle("/authority", grant)["result"]["did"], did)
            self.assertEqual(referee.handle("/authority", grant)["result"]["did"], did)

            def emit(request):
                cap = "repo.create:com.example.object"
                args = {
                    **self.call,
                    **grant,
                    "requestId": request,
                    "capabilities": [cap],
                }
                key = jobs.accept(args, True)
                with patch.object(
                    jobs,
                    "run",
                    side_effect=lambda m, o, a, p, call, c: call(
                        cap, {"$type": "com.example.object", "n": 1}
                    ),
                ):
                    jobs.execute_one(key)
                return jobs.snapshot(key)

            first = emit("public-write-00001")
            self.assertEqual(first["status"], "complete")
            self.assertEqual(first["result"], emit("public-write-00001")["result"])
            referee.handle("/authority", {**grant, "revoke": True})
            self.assertEqual(emit("public-write-00002")["code"], 403)
            self.assertEqual(calls.count("/ident/device-account"), 1)
            self.assertEqual(calls.count("/xrpc/com.atproto.repo.createRecord"), 1)
            self.assertFalse(authority.approved_collection(referee.MATCH))
