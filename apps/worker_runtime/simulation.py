"""Room-scoped Wasm stores and a bounded, monotonic tick scheduler."""

from dataclasses import dataclass
from secrets import token_hex
from threading import Condition, Thread
from time import monotonic

import wasmtime as wasm

from executor import (
    MAX_MESSAGE,
    compiled,
    configure_store,
    encode,
    engine,
    invoke_guest,
)


MAX_CONNECTIONS = 24
MAX_ROOMS = 8
MAX_ROOMS_PER_PUBLISHER = 3
IDLE_SECONDS = 15
CONNECT_SECONDS = 10
STEP_FUEL = 500_000


class RoomError(Exception):
    def __init__(self, status, message):
        self.status = status
        super().__init__(message)


@dataclass
class Player:
    actor: str
    id: str
    deadline: float
    connect_by: float
    streaming: bool = False
    next_input: float = 0


def compile_room(module):
    compiled_module = compiled(bytes(module))
    if compiled_module.imports:
        raise ValueError("Room worker imports are unsupported")
    return compiled_module


class Room:
    def __init__(self, module, tick_hz, capacity, now):
        compiled_module = compile_room(module)
        self.store = wasm.Store(engine())
        try:
            configure_store(self.store)
            self.exports = wasm.Instance(self.store, compiled_module, []).exports(
                self.store
            )
        except Exception:
            self.store.close()
            raise
        self.players = {}
        self.capacity = capacity
        self.tick_hz = tick_hz
        self.sequence = 0
        self.snapshot = b""
        self.next_tick = now
        self.empty_since = now

    def event(self, operation, player=None, data=None):
        self.store.set_fuel(STEP_FUEL)
        return invoke_guest(
            self.store,
            self.exports,
            {
                "operation": operation,
                "actor": player.actor if player else None,
                "player": player.id if player else None,
                "tick": self.sequence,
                "tickHz": self.tick_hz,
                "input": data,
            },
        )

    def tick(self, now):
        self.sequence += 1
        state = self.event("room.tick")
        line = encode({"tick": self.sequence, "state": state})
        if len(line) > MAX_MESSAGE:
            raise ValueError("Snapshot exceeds limit")
        self.snapshot = line + b"\n"
        # Skip elapsed clock slots during a stall instead of accumulating work.
        period = 1 / self.tick_hz
        self.next_tick += period
        if self.next_tick <= now:
            self.next_tick = now + period


class Simulations:
    def __init__(self, clock=monotonic):
        self.clock = clock
        self.changed = Condition()
        self.rooms = {}
        self.connections = {}

    def destroy(self, key, room):
        del self.rooms[key]
        for token in room.players:
            del self.connections[token]
        room.store.close()
        self.changed.notify_all()

    def remove(self, key, room, token):
        player = room.players.pop(token)
        del self.connections[token]
        if not room.players:
            room.empty_since = self.clock()
        try:
            room.event("room.leave", player)
        except Exception:
            self.destroy(key, room)
        self.changed.notify_all()

    def advance(self):
        now = self.clock()
        next_due = now + 1
        for key, room in list(self.rooms.items()):
            for token, player in list(room.players.items()):
                deadline = player.deadline if player.streaming else player.connect_by
                if now >= deadline:
                    self.remove(key, room, token)
                    if key not in self.rooms:
                        break
                else:
                    next_due = min(next_due, deadline)
            if key not in self.rooms:
                continue
            if not room.players:
                if now >= room.empty_since + IDLE_SECONDS:
                    self.destroy(key, room)
                continue
            if room.next_tick <= now:
                try:
                    room.tick(now)
                except Exception:
                    self.destroy(key, room)
                    continue
                self.changed.notify_all()
            next_due = min(next_due, room.next_tick)
        return max(0, next_due - self.clock())

    def start(self):
        def schedule():
            with self.changed:
                while True:
                    self.changed.wait(self.advance())

        Thread(target=schedule, daemon=True, name="wasm-room-ticks").start()

    def join(self, key, actor, module, tick_hz, capacity, lifetime):
        now = self.clock()
        with self.changed:
            if len(self.connections) >= MAX_CONNECTIONS:
                raise RoomError(503, "Room worker capacity reached.")
            room = self.rooms.get(key)
            if room is None:
                if (
                    len(self.rooms) >= MAX_ROOMS
                    or sum(existing[0] == key[0] for existing in self.rooms)
                    >= MAX_ROOMS_PER_PUBLISHER
                ):
                    raise RoomError(503, "Room worker capacity reached.")
                try:
                    room = self.rooms[key] = Room(module, tick_hz, capacity, now)
                except Exception as error:
                    raise RoomError(422, "The room worker could not start.") from error
            if len(room.players) >= room.capacity:
                raise RoomError(409, "This room is full.")
            if any(existing.actor == actor for existing in room.players.values()):
                raise RoomError(409, "This account is already in the room.")
            token = token_hex(32)
            player = Player(
                actor,
                token_hex(16),
                now + lifetime,
                now + min(CONNECT_SECONDS, lifetime),
            )
            try:
                room.event("room.join", player)
            except Exception as error:
                self.destroy(key, room)
                raise RoomError(422, "The room worker stopped at join.") from error
            room.players[token] = player
            self.connections[token] = key, room, player
            self.changed.notify_all()
            return {"ticket": token, "player": player.id}

    def lookup(self, token):
        connection = self.connections.get(token)
        if not connection or self.clock() >= connection[2].deadline:
            raise RoomError(410, "Join the room again.")
        return connection

    def input(self, token, value):
        with self.changed:
            key, room, player = self.lookup(token)
            if not player.streaming:
                raise RoomError(409, "Connect to the room first.")
            now = self.clock()
            if now < player.next_input:
                raise RoomError(429, "Room inputs are arriving too quickly.")
            player.next_input = now + 1 / 30
            try:
                room.event("room.input", player, value)
            except Exception as error:
                self.destroy(key, room)
                raise RoomError(422, "The room worker stopped.") from error

    def leave(self, token):
        with self.changed:
            connection = self.connections.get(token)
            if connection:
                self.remove(connection[0], connection[1], token)

    def open_stream(self, token):
        with self.changed:
            _, room, player = self.lookup(token)
            if player.streaming:
                raise RoomError(409, "This connection already has a snapshot stream.")
            player.streaming = True
            self.changed.notify_all()
        return SnapshotStream(self, token, room)


class SnapshotStream:
    def __init__(self, simulations, token, room):
        self.simulations = simulations
        self.token = token
        self.room = room
        self.last = 0

    def __iter__(self):
        return self

    def __next__(self):
        with self.simulations.changed:
            if not self.simulations.changed.wait_for(
                lambda: self.token not in self.simulations.connections
                or self.room.sequence > self.last,
                timeout=5,
            ):
                return b"\n"
            if self.token not in self.simulations.connections:
                raise StopIteration
            self.last = self.room.sequence
            return self.room.snapshot

    def close(self):
        self.simulations.leave(self.token)
