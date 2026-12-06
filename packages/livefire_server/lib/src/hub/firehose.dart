/// The atproto firehose consumer behind the games hub: one WebSocket to a
/// PDS's `com.atproto.sync.subscribeRepos` (or a relay's), every repository
/// commit decoded (header, then the message, then its blocks) and handed to
/// a sink, with the cursor kept so a restart resumes where it stopped.
///
/// The network is the catalog: nothing here writes a record. The hub
/// directory filters what it is given (docs/games_hub.md).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:atproto_core/atproto_core.dart' as core;

/// One operation in a commit: `create`, `update` or `delete` at
/// `<collection>/<rkey>`, the record's CID, and the record itself when the
/// commit carried it in its blocks.
final class FirehoseOp {
  const FirehoseOp({
    required this.action,
    required this.path,
    required this.cid,
    required this.record,
  });

  final String action;
  final String path;
  final String? cid;

  /// Null for deletes (and, on a feed that inlines nothing, if the block was
  /// not in the commit).
  final Map<String, dynamic>? record;

  String get collection => path.split('/').first;
  String get rkey => path.substring(path.indexOf('/') + 1);
}

/// A repository commit: who changed what, at which sequence number.
final class FirehoseCommit {
  const FirehoseCommit({
    required this.seq,
    required this.repo,
    required this.time,
    required this.ops,
  });

  final int seq;
  final String repo;
  final DateTime time;
  final List<FirehoseOp> ops;
}

/// What a consumer does with commits.
abstract interface class FirehoseSink {
  /// Indexes (or ignores) one commit. Throwing logs the error and moves on;
  /// the cursor still advances.
  Future<void> onCommit(FirehoseCommit commit);

  /// The cursor to resume from (null: from now).
  int? cursor();

  /// Persists the cursor after a commit was handled.
  Future<void> saveCursor(int seq);
}

/// Connects, decodes, reconnects. Backoff doubles from 1 s to 30 s between
/// failed attempts and resets on a delivered commit.
final class FirehoseConsumer {
  FirehoseConsumer({
    required this.endpoint,
    required this.sink,
    this.log,
    this.retryBase = const Duration(seconds: 1),
    this.retryMax = const Duration(seconds: 30),
  });

  /// `wss://host/xrpc/com.atproto.sync.subscribeRepos`; a `cursor` query
  /// parameter is added on connect.
  final Uri endpoint;
  final FirehoseSink sink;
  final void Function(String message)? log;
  final Duration retryBase, retryMax;

  WebSocket? _socket;
  Timer? _retry;
  int _failures = 0;
  bool _stopped = true;
  int _epoch = 0;

  /// Commits delivered since start (for the panel and tests).
  int get delivered => _delivered;
  int _delivered = 0;

  bool get connected => _socket?.readyState == WebSocket.open;

  void start() {
    if (!_stopped) return;
    _stopped = false;
    unawaited(_connect(++_epoch));
  }

  Future<void> stop() async {
    _stopped = true;
    _epoch++;
    _retry?.cancel();
    final socket = _socket;
    _socket = null;
    await socket?.close();
  }

  Future<void> _connect(int epoch) async {
    final cursor = sink.cursor();
    final uri = endpoint.replace(
      queryParameters: {if (cursor != null) 'cursor': '$cursor'},
    );
    final url = cursor == null ? uri.toString().replaceFirst(RegExp(r'\?$'), '') : uri.toString();
    try {
      final socket = _socket = await WebSocket.connect(
        url,
        headers: {'User-Agent': 'livefire-hub/0.1'},
      ).timeout(const Duration(seconds: 20));
      if (_stopped || epoch != _epoch) {
        await socket.close();
        return;
      }
      _failures = 0;
      log?.call('firehose: connected to $url');
      socket.listen(
        (data) => _onData(data, epoch),
        onError: (Object error) => _drop(epoch, 'error: $error'),
        onDone: () => _drop(epoch, 'closed by peer'),
        cancelOnError: true,
      );
    } catch (error) {
      _drop(epoch, 'connect failed: $error');
    }
  }

  void _onData(Object data, int epoch) {
    if (epoch != _epoch) return;
    if (data is! List<int>) return;
    try {
      _handle(Uint8List.fromList(data));
    } on FormatException catch (error) {
      log?.call('firehose: undecodable frame: ${error.message}');
    } catch (error) {
      // A frame the decoder tripped over must never take the node down.
      log?.call('firehose: frame not handled: $error');
    }
  }

  /// Decodes one frame and dispatches its commits using `atproto_core`.
  void _handle(Uint8List frame) {
    final (header, message) = decodeFrame(frame);
    final type = header['t'];
    if (type is! String) {
      throw const FormatException('not a firehose frame');
    }
    if (type == '!info') {
      log?.call('firehose: info ${header['message'] ?? ''}');
      return;
    }
    if (type == '-error' || header['op'] == -1) {
      log?.call(
        'firehose: error ${header['error'] ?? ''} ${header['message'] ?? ''}',
      );
      return;
    }
    // '#' (older repos) and '#commit' carry a repository commit; the
    // '#identity', '#account', … variants do not.
    if (type != '#' && type != '#commit') return;
    if (message == null) {
      throw const FormatException('commit frame without a message');
    }
    final seq = message['seq'], repo = message['repo'];
    if (seq is! int || repo is! String) {
      throw const FormatException('commit without seq/repo');
    }
    final blocks = message['blocks'];
    final decoded = blocks is List && blocks.isNotEmpty
        ? core.decodeCar(Uint8List.fromList(blocks.cast<int>()))
        : const <String, Map<String, dynamic>>{};
    final rawOps = message['ops'];
    final ops = <FirehoseOp>[
      if (rawOps is List)
        for (final op in rawOps)
          if (op is Map && op['action'] is String && op['path'] is String)
            FirehoseOp(
              action: op['action'] as String,
              path: op['path'] as String,
              cid: _cid(op['cid']),
              record: _record(op, decoded),
            ),
    ];
    final time =
        DateTime.tryParse(message['time'] as String? ?? '') ??
        DateTime.now().toUtc();
    final commit = FirehoseCommit(seq: seq, repo: repo, time: time, ops: ops);
    _delivered++;
    unawaited(_dispatch(commit));
  }

  /// A CID as the wire carries it: a string, raw CBOR tag-42 bytes, or a
  /// normalized `{r'$link': cid}` map.
  static String? _cid(Object? value) => switch (value) {
        String() => value,
        List<int>() => _decodeCidBytes(value),
        List() => _decodeCidBytes(value.cast<int>()),
        Map() => (value[r'$link'] ?? value['/']) as String?,
        _ => null,
      };

  static String? _decodeCidBytes(List<int> bytes) {
    try {
      return core.CID.fromList(bytes).toString();
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? _record(
    Map op,
    Map<String, Map<String, dynamic>> blocks,
  ) {
    if (op['action'] == 'delete') return null;
    // Newer repos inline the record in the op; otherwise it is in the blocks.
    final inlined = op['record'];
    if (inlined is Map<String, dynamic>) return inlined;
    final cid = _cid(op['cid']);
    return cid == null ? null : blocks[cid];
  }

  Future<void> _dispatch(FirehoseCommit commit) async {
    try {
      await sink.onCommit(commit);
    } catch (error) {
      log?.call('firehose: commit ${commit.seq} not indexed: $error');
    }
    try {
      await sink.saveCursor(commit.seq);
    } catch (error) {
      log?.call('firehose: cursor not saved: $error');
    }
  }

  void _drop(int epoch, String why) {
    if (epoch != _epoch || _stopped) return;
    _socket = null;
    _failures++;
    final delay = retryBase * pow(2, min(_failures, 10));
    final wait = delay > retryMax ? retryMax : delay;
    log?.call('firehose: $why; reconnecting in ${wait.inSeconds}s');
    _retry?.cancel();
    _retry = Timer(wait, () => unawaited(_connect(++_epoch)));
  }
}

/// Convenience for logs that go to stderr.
void stderrLog(String message) => stderr.writeln('hub: $message');

/// Decodes a 2-part CBOR firehose frame using `atproto_core`.
(Map<String, dynamic>, Map<String, dynamic>?) decodeFrame(Uint8List frame) {
  final framed = Uint8List(frame.length + 1)..[0] = 0x82;
  framed.setRange(1, framed.length, frame);
  try {
    final decoded = core.cbor.decode(framed);
    if (decoded is List && decoded.length >= 2 && decoded[0] is Map) {
      final header = Map<String, dynamic>.from(decoded[0] as Map);
      final type = header['t'];
      if (type != '#' && type != '#commit') return (header, null);
      if (decoded[1] is Map) {
        return (header, Map<String, dynamic>.from(decoded[1] as Map));
      }
    }
  } catch (_) {
    // Some non-commit frames (e.g. single-map info/noise) have only 1 item.
    final single = core.cbor.decode(frame);
    if (single is Map) {
      return (Map<String, dynamic>.from(single), null);
    }
  }
  throw const FormatException('not a firehose frame');
}

/// The JSON a commit's record decodes to, for tests.
String frameJson(Uint8List frame) => jsonEncode(decodeFrame(frame).$2);
