import base64
import json
import os
import ssl
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from wsgiref.simple_server import make_server, WSGIRequestHandler
from cryptography.fernet import Fernet
from wasmtime import wat2wasm
from test_executor import CALL
import server

with tempfile.TemporaryDirectory() as d:
    cert = Path(d) / "cert.pem"
    key = Path(d) / "key.pem"
    subprocess.run(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-keyout",
            str(key),
            "-out",
            str(cert),
            "-days",
            "1",
            "-subj",
            "/CN=localhost",
            "-addext",
            "subjectAltName=DNS:localhost",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=True,
    )

    class Provider(BaseHTTPRequestHandler):
        calls = 0

        def do_POST(self):
            assert self.headers["Authorization"] == "Bearer fixture-private-key"
            assert (
                json.loads(self.rfile.read(int(self.headers["Content-Length"]))) == {}
            )
            Provider.calls += 1
            self.send_response(200)
            self.end_headers()
            self.wfile.write(
                json.dumps(
                    {"selected": {"calls": Provider.calls}, "other": "not returned"}
                ).encode()
            )

        def log_message(self, *args):
            pass

    provider = HTTPServer(("127.0.0.1", 0), Provider)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    provider.socket = ctx.wrap_socket(provider.socket, server_side=True)
    threading.Thread(target=provider.serve_forever, daemon=True).start()
    profile = Path(d) / "profiles.json"
    profile.write_text(
        json.dumps(
            {
                "fixture": {
                    "url": f"https://localhost:{provider.server_port}/work",
                    "resultField": "selected",
                }
            }
        )
    )
    os.environ.update(
        WORKER_DATA=d,
        WORKER_PROFILES=str(profile),
        WORKER_ENCRYPTION_KEY=Fernet.generate_key().decode(),
        WORKER_EXECUTOR_TOKEN="t" * 40,
        SSL_CERT_FILE=str(cert),
    )
    server.init_db()
    import jobs
    import time

    def consume():
        while True:
            if not jobs.execute_one():
                time.sleep(0.05)

    threading.Thread(target=consume, daemon=True).start()

    class Quiet(WSGIRequestHandler):
        def log_message(self, *args):
            pass

    http = make_server("127.0.0.1", 0, server.application, handler_class=Quiet)
    print(
        json.dumps(
            {
                "port": http.server_port,
                "module": base64.b64encode(wat2wasm(CALL)).decode(),
            }
        ),
        flush=True,
    )
    http.serve_forever()
