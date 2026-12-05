import io
import json
import os
import tempfile
import unittest
from unittest.mock import patch

import server


class OperatorDiagnosticsTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.operator = "o" * 40
        self.executor = "e" * 40
        config = patch.dict(
            os.environ,
            WORKER_DATA=directory.name,
            WORKER_OPERATOR_TOKEN=self.operator,
            WORKER_EXECUTOR_TOKEN=self.executor,
        )
        config.start()
        self.addCleanup(config.stop)
        server.init_db()
        with server.connect() as db:
            db.execute(
                """INSERT INTO jobs(id,scope,release,actor,digest,created,
                asynchronous,status,module,args,error) VALUES (?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    "one",
                    "g/did:web:studio.example.com/abcd",
                    "release",
                    "player",
                    "digest",
                    1,
                    1,
                    "uncertain",
                    "module",
                    b"private payload",
                    "private error",
                ),
            )

    def request(self, path, token, query="", method="GET"):
        status = []
        body = server.application(
            {
                "PATH_INFO": path,
                "REQUEST_METHOD": method,
                "QUERY_STRING": query,
                "HTTP_AUTHORIZATION": "Bearer " + token,
                "wsgi.input": io.BytesIO(),
            },
            lambda line, headers: status.append(int(line.split()[0])),
        )
        return status[0], json.loads(b"".join(body))

    def test_separate_read_only_token(self):
        self.assertEqual(
            self.request("/operator/health", self.operator),
            (200, {"database": "ready"}),
        )
        self.assertEqual(self.request("/operator/jobs", self.executor)[0], 401)
        self.assertEqual(self.request("/jobs", self.operator, method="POST")[0], 401)
        self.assertEqual(
            self.request("/operator/jobs", self.operator, method="POST")[0], 405
        )

    def test_filtered_jobs_expose_only_safe_metadata(self):
        code, result = self.request("/operator/jobs", self.operator, "status=uncertain")
        self.assertEqual(code, 200)
        self.assertEqual(len(result["jobs"]), 1)
        self.assertEqual(
            set(result["jobs"][0]),
            {"id", "scope", "release", "status", "step", "created"},
        )
        self.assertEqual(
            self.request("/operator/jobs", self.operator, "status=queued")[1]["jobs"],
            [],
        )
        self.assertEqual(
            self.request("/operator/jobs", self.operator, "unknown=parameter")[0], 400
        )
