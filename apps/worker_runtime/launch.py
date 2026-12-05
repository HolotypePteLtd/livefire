"""Supervise the HTTP and queue processes together under one container."""

import signal
import subprocess
import sys
import time

from server import init_db


def main():
    init_db()
    stopping = False

    def stop(*_):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    http = subprocess.Popen(
        [
            sys.executable,
            "-m",
            "gunicorn",
            "--no-control-socket",
            "--bind",
            "0.0.0.0:8080",
            "--workers",
            "2",
            "--threads",
            "1",
            "--timeout",
            "30",
            "server:application",
        ]
    )
    rooms = subprocess.Popen(
        [
            sys.executable,
            "-m",
            "gunicorn",
            "--no-control-socket",
            "--bind",
            "0.0.0.0:8081",
            "--workers",
            "1",
            "--threads",
            "40",
            "--timeout",
            "30",
            "room_server:application",
        ]
    )
    worker = None
    try:
        while not stopping and http.poll() is None and rooms.poll() is None:
            if worker is None or worker.poll() is not None:
                worker = subprocess.Popen([sys.executable, "jobs.py"])
            time.sleep(0.5)
    finally:
        for child in (worker, http, rooms):
            if child and child.poll() is None:
                child.terminate()
        for child in (worker, http, rooms):
            if child:
                try:
                    child.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
    return 0 if stopping else http.returncode or rooms.returncode or 1


if __name__ == "__main__":
    sys.exit(main())
