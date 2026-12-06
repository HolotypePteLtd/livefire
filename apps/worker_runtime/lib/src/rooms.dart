import 'dart:async';
import 'dart:convert';

import 'common.dart';
import 'wasm_host.dart';

const _maxRooms = 8;
const _maxPublisherRooms = 3;
const _maxConnections = 24;
const _idleSeconds = 15;
const _connectSeconds = 10;

final _recordCid = RegExp(r'^bafyre[a-z2-7]{53}$');
final _roomKey = RegExp(r'^[0-9a-f]{64}$');

typedef RoomIdentity = ({
  String publisher,
  String scope,
  String release,
  String room,
});

class Rooms {
  Rooms(this.host);
  final WasmHost host;
  final _serial = Serial();
  final _clock = Stopwatch()..start();
  final _rooms = <RoomIdentity, _Room>{};
  final _connections = <String, (_Room, _Player)>{};
  var _sequence = 0;
  var _stopped = false;
  Timer? _timer;

  double get _now => _clock.elapsedMicroseconds / 1000000;

  Future<Json> validate(Json body) async {
    try {
      await host.validate(decodeModule(body['module']), 'room');
    } catch (_) {
      throw const Refused(422, 'The room worker could not compile.');
    }
    return {'ok': true};
  }

  Future<Json> join(Json body) async {
    String identity(String field, int maximum) {
      final value = body[field];
      if (value is! String || value.isEmpty || value.length > maximum) {
        throw const Refused(400, 'Invalid room identity.');
      }
      return value;
    }

    int policy(String field, int maximum) {
      final value = body[field];
      if (value is! int || value < 1 || value > maximum) {
        throw const Refused(400, 'Invalid room policy.');
      }
      return value;
    }

    final key = (
      publisher: identity('publisher', 261),
      scope: identity('scope', 400),
      release: string(body['release']),
      room: string(body['room']),
    );
    final actor = identity('actor', 261);
    if (!_recordCid.hasMatch(key.release) || !_roomKey.hasMatch(key.room)) {
      throw const Refused(400, 'Invalid room release or invitation.');
    }
    final capacity = policy('capacity', 8);
    final tickHz = policy('tickHz', 30);
    final lifetime = policy('lifetime', 1800);
    final module = decodeModule(body['module']);
    return _serial.run(() async {
      final now = _now;
      if (_stopped || _connections.length >= _maxConnections) {
        throw const Refused(503, 'Room worker capacity reached.');
      }
      var existing = _rooms[key];
      if (existing == null) {
        if (_rooms.length >= _maxRooms ||
            _rooms.keys
                    .where((room) => room.publisher == key.publisher)
                    .length >=
                _maxPublisherRooms) {
          throw const Refused(503, 'Room worker capacity reached.');
        }
        final id = ++_sequence;
        try {
          await host.request({
            'type': 'open-room',
            'room': id,
            'module': base64Encode(module),
          });
        } on WasmFailure {
          throw const Refused(422, 'The room worker could not start.');
        }
        existing = _rooms[key] = _Room(id, key, capacity, tickHz, now);
      }
      final room = existing;
      if (room.players.length >= room.capacity)
        throw const Refused(409, 'This room is full.');
      if (room.players.values.any((player) => player.actor == actor)) {
        throw const Refused(409, 'This account is already in the room.');
      }

      final ticket = randomHex(32);
      final player = _Player(
        actor,
        randomHex(16),
        now + lifetime,
        now + (lifetime < _connectSeconds ? lifetime : _connectSeconds),
      );
      try {
        await _event(room, 'room.join', player);
      } on WasmFailure {
        await _destroy(room);
        throw const Refused(422, 'The room worker stopped at join.');
      }
      room.players[ticket] = player;
      _connections[ticket] = (room, player);
      _schedule(Duration.zero);
      return {'ticket': ticket, 'player': player.id};
    });
  }

  Future<Json> input(String ticket, Object? value) => _serial.run(() async {
    final (room, player) = _lookup(ticket);
    if (!player.streaming)
      throw const Refused(409, 'Connect to the room first.');
    final now = _now;
    if (now < player.nextInput)
      throw const Refused(429, 'Room inputs are arriving too quickly.');
    player.nextInput = now + 1 / 30;
    try {
      await _event(room, 'room.input', player, value);
    } on WasmFailure {
      await _destroy(room);
      throw const Refused(422, 'The room worker stopped.');
    }
    return {'ok': true};
  });

  Future<Json> leave(String ticket) => _serial.run(() async {
    if (_connections[ticket] case (final room, _)) {
      await _remove(room, ticket);
    }
    return {'ok': true};
  });

  Future<Stream<List<int>>> stream(String ticket) => _serial.run(() {
    final (room, player) = _lookup(ticket);
    if (player.streaming)
      throw const Refused(
        409,
        'This connection already has a snapshot stream.',
      );
    player.streaming = true;
    return _snapshots(room, ticket);
  });

  (_Room, _Player) _lookup(String ticket) {
    final found = _connections[ticket];
    if (found == null || _now >= found.$2.deadline)
      throw const Refused(410, 'Join the room again.');
    return found;
  }

  Stream<List<int>> _snapshots(_Room room, String ticket) async* {
    var last = 0;
    try {
      while (_connections.containsKey(ticket)) {
        final sequence = room.sequence;
        final snapshot = room.snapshot;
        if (sequence > last && snapshot != null) {
          last = sequence;
          yield snapshot;
          continue;
        }
        final changed = await room.changed.future
            .then((_) => true)
            .timeout(const Duration(seconds: 5), onTimeout: () => false);
        if (!changed) yield const [10];
      }
    } finally {
      await leave(ticket);
    }
  }

  Future<Object?> _event(
    _Room room,
    String kind, [
    _Player? player,
    Object? input,
  ]) => host.request({
    'type': 'room-event',
    'room': room.id,
    'input': {
      'operation': kind,
      'actor': player?.actor,
      'player': player?.id,
      'tick': room.sequence,
      'tickHz': room.tickHz,
      'input': input,
    },
  });

  Future<void> _remove(_Room room, String ticket) async {
    final player = room.players.remove(ticket)!;
    _connections.remove(ticket);
    room.notify();
    if (room.players.isEmpty) room.emptySince = _now;
    try {
      await _event(room, 'room.leave', player);
    } on WasmFailure {
      await _destroy(room);
    }
  }

  Future<void> _destroy(_Room room) async {
    _rooms.remove(room.key);
    for (final ticket in room.players.keys) {
      _connections.remove(ticket);
    }
    room.notify();
    try {
      await host.request({'type': 'close-room', 'room': room.id});
    } on WasmFailure {
      // An exited engine has already freed the room.
    }
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    if (_stopped || _rooms.isEmpty) return;
    _timer = Timer(delay, () => unawaited(_serial.run(_advance)));
  }

  Future<void> _advance() async {
    if (_stopped) return;
    final now = _now;
    var next = now + 1;
    for (final room in _rooms.values.toList()) {
      for (final entry in room.players.entries.toList()) {
        final player = entry.value;
        final deadline = player.streaming ? player.deadline : player.connectBy;
        if (now >= deadline) {
          await _remove(room, entry.key);
          if (!_rooms.containsKey(room.key)) break;
        } else if (deadline < next) {
          next = deadline;
        }
      }
      if (!_rooms.containsKey(room.key)) continue;
      if (room.players.isEmpty) {
        if (now >= room.emptySince + _idleSeconds) await _destroy(room);
        continue;
      }

      if (room.nextTick <= now) {
        try {
          room.sequence++;
          final result = await _event(room, 'room.tick');
          final snapshot = encode({'tick': room.sequence, 'state': result});
          if (snapshot.length > 65536)
            throw WasmFailure('Snapshot exceeds limit');
          room.snapshot = [...snapshot, 10];
          final period = 1 / room.tickHz;
          room.nextTick += period;
          if (room.nextTick <= now) room.nextTick = now + period;
          room.notify();
        } on WasmFailure {
          await _destroy(room);
          continue;
        }
      }
      if (room.nextTick < next) next = room.nextTick;
    }
    final delay = ((next - _now) * 1000000).round().clamp(0, 1000000);
    _schedule(Duration(microseconds: delay));
  }

  Future<void> close() async {
    _stopped = true;
    _timer?.cancel();
    await _serial.run(() {
      for (final room in _rooms.values) {
        room.notify();
      }
      _connections.clear();
      _rooms.clear();
    });
    await host.close();
  }
}

class _Player {
  _Player(this.actor, this.id, this.deadline, this.connectBy);
  final String actor, id;
  final double deadline, connectBy;
  var streaming = false;
  double nextInput = 0;
}

class _Room {
  _Room(this.id, this.key, this.capacity, this.tickHz, this.nextTick)
    : emptySince = nextTick;
  final int id, capacity, tickHz;
  final RoomIdentity key;
  final players = <String, _Player>{};
  int sequence = 0;
  List<int>? snapshot;
  double nextTick, emptySince;
  Completer<void> changed = Completer();

  void notify() {
    final previous = changed;
    changed = Completer();
    previous.complete();
  }
}

String roomTicket(Json body) {
  final ticket = string(body['ticket']);
  if (!_roomKey.hasMatch(ticket))
    throw const Refused(400, 'Invalid room ticket.');
  return ticket;
}
