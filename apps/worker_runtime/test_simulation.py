import json
import unittest

from wasmtime import wat2wasm

from simulation import IDLE_SECONDS, RoomError, Simulations
from test_executor import CALL


# Each invocation increments a Wasm global and returns a digit from memory.
# Separate invocations must share a store only within the same pinned room.
COUNTER = """(module
  (memory (export "memory") 1)
  (data (i32.const 0) "0123456789")
  (global $calls (mut i32) (i32.const 0))
  (func (export "alloc") (param i32) (result i32) (i32.const 1024))
  (func (export "invoke") (param i32 i32) (result i64)
    global.get $calls i32.const 1 i32.add i32.const 10 i32.rem_u global.set $calls
    global.get $calls i64.extend_i32_u i64.const 32 i64.shl i64.const 1 i64.or))"""


class SimulationTest(unittest.TestCase):
    def setUp(self):
        self.time = 0
        self.host = Simulations(clock=lambda: self.time)
        self.addCleanup(self.release_rooms)
        self.key = ("owner", "g/owner/game", "version-one", "invitation")
        self.module = wat2wasm(COUNTER)

    def release_rooms(self):
        with self.host.changed:
            for key, room in list(self.host.rooms.items()):
                self.host.destroy(key, room)

    def advance(self, seconds):
        self.time += seconds
        with self.host.changed:
            self.host.advance()

    def join(self, actor, key=None, module=None, lifetime=60):
        return self.host.join(
            key or self.key, actor, module or self.module, 10, 2, lifetime
        )

    def test_two_players_share_ticks_and_published_releases_are_isolated(self):
        one = self.host.open_stream(self.join("alice")["ticket"])
        two = self.host.open_stream(self.join("bob")["ticket"])
        other = self.host.open_stream(
            self.join(
                "alice",
                (
                    *self.key[:2],
                    "version-two",
                    self.key[3],
                ),
            )["ticket"]
        )
        self.advance(0)
        self.assertEqual(json.loads(next(one)), {"tick": 1, "state": 3})
        self.assertEqual(json.loads(next(two)), {"tick": 1, "state": 3})
        self.assertEqual(json.loads(next(other)), {"tick": 1, "state": 2})
        self.host.input(one.token, {"move": "left"})
        with self.assertRaisesRegex(RoomError, "quickly"):
            self.host.input(one.token, {"move": "right"})
        self.advance(0.1)
        self.assertEqual(json.loads(next(two)), {"tick": 2, "state": 5})

    def test_capacity_disconnection_and_idle_unload(self):
        one = self.host.open_stream(self.join("alice")["ticket"])
        two = self.host.open_stream(self.join("bob")["ticket"])
        with self.assertRaisesRegex(RoomError, "full"):
            self.join("other")
        one.close()
        two.close()
        self.advance(IDLE_SECONDS + 1)
        self.assertEqual({}, self.host.rooms)
        rejoined = self.host.open_stream(self.join("alice")["ticket"])
        self.advance(0)
        self.assertEqual(json.loads(next(rejoined)), {"tick": 1, "state": 2})

    def test_expired_connections_and_imports(self):
        with self.assertRaisesRegex(RoomError, "could not start"):
            self.join("alice", module=wat2wasm(CALL))
        stream = self.host.open_stream(self.join("alice", lifetime=2)["ticket"])
        self.advance(2)
        with self.assertRaises(StopIteration):
            next(stream)
        with self.assertRaisesRegex(RoomError, "Join"):
            self.host.input(stream.token, None)
