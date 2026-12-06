import 'dart:async';

import 'package:http/http.dart' as http;

import '../identity/guest_account_client.dart';
import '../identity/guest_account_store.dart';
import '../room_client.dart';

export '../identity/es256.dart';
export '../identity/guest_account_client.dart'
    show
        GuestIdentityException,
        GuestPlayerSession,
        LivefireIdentity;
export '../identity/guest_account_store.dart';
export '../identity/guest_account_store_memory.dart'
    if (dart.library.js_interop) '../identity/guest_account_store_web.dart'
    show defaultGuestAccountStore;

/// A typed room invitation: the play URL a backend handed out (it
/// carries the one-time `?token=`), plus an optional fresh-ticket
/// callback for reconnects.
///
/// Build one from the admin API's `room.url`, or from parts:
///
/// ```dart
/// final invite = RoomInvite.forRoom(
///   nodeUrl: Uri.parse('https://rooms.example.com'),
///   roomKey: 'demo',
///   joinToken: token,
/// );
/// ```
final class RoomInvite {
  RoomInvite({required this.url, this.refreshToken});

  /// `wss(s)://…/play/<roomKey>?token=<one-time ticket>`.
  final Uri url;

  /// Returns a play URL with a FRESH one-time ticket — wired to the
  /// game backend (or [LivefireIdentity.playUrl] for guest tickets) so
  /// [RoomClient] reconnects never reuse a consumed token.
  final Future<Uri> Function()? refreshToken;

  factory RoomInvite.fromUrl(String url) => RoomInvite(url: Uri.parse(url));

  factory RoomInvite.forRoom({
    required Uri nodeUrl,
    required String roomKey,
    String? joinToken,
    Future<Uri> Function()? refreshToken,
  }) {
    final base = nodeUrl.replace(
      scheme: nodeUrl.scheme == 'https' ? 'wss' : 'ws',
      path: '/play/$roomKey',
    );
    return RoomInvite(
      url: joinToken == null
          ? base
          : base.replace(queryParameters: {'token': joinToken}),
      refreshToken: refreshToken,
    );
  }

  /// The room key from the play URL path (`/play/<roomKey>`).
  String get roomKey {
    final match = RegExp(r'^/play/([A-Za-z0-9_-]+)$').firstMatch(url.path);
    return match?.group(1) ?? '';
  }

  /// The one-time join token, when the URL carries one.
  String get joinToken => url.queryParameters['token'] ?? '';
}

/// The concrete JSON room client: snapshots surface as decoded
/// `Map`s inside [RoomSnapshot] — the shape every stock template
/// speaks. Subclass [RoomClient] for typed snapshots; the engine entry
/// point (`package:livefire/engine.dart`) has the authority side.
final class JsonRoomClient extends RoomClient<RoomSnapshot> {
  JsonRoomClient({
    required super.uri,
    required super.name,
    super.protocolVersion = 1,
    super.connector,
    super.wireCodec,
    super.ticketRefresher,
  });

  @override
  RoomSnapshot decodeSnapshot(Map<String, dynamic> data) =>
      RoomSnapshot(data);
}

/// `livefire.rooms` — join a room from an invitation.
final class LivefireRooms {
  LivefireRooms({required this.identity});

  final LivefireIdentity identity;

  /// Joins (or resumes) the room [invite] points at. With [identity]
  /// (a [GuestPlayerSession] from [LivefireIdentity.ensureGuest]),
  /// reconnects acquire fresh DID-bearing tickets through the guest
  /// session; otherwise they use [RoomInvite.refreshToken] when set.
  ///
  /// Resolves once the room answers the join handshake — the first
  /// snapshot follows immediately on `onChanged`.
  Future<JsonRoomClient> join(
    RoomInvite invite, {
    String name = 'Player',
    GuestPlayerSession? identity,
  }) async {
    Future<Uri> Function()? refresher = invite.refreshToken;
    if (identity != null) {
      // Fresh DID-bearing ticket per reconnect attempt, minted through
      // the guest session this join was authenticated with.
      refresher = () => this.identity.playUrl(invite.roomKey);
    }
    final client = JsonRoomClient(
      uri: invite.url,
      name: name,
      ticketRefresher: refresher,
    );
    await client.connect();
    return client;
  }
}

/// The Livefire player facade — one object, one import
/// (`package:livefire/livefire.dart`):
///
/// ```dart
/// final livefire = Livefire('https://rooms.example.com');
/// final guest = await livefire.identity.ensureGuest();
/// final room = await livefire.rooms.join(invite, name: 'Sam', identity: guest);
/// room.onChanged = () => draw(room.latest!.players);
/// ```
final class Livefire {
  Livefire(
    String nodeUrl, {
    http.Client? httpClient,
    GuestAccountStore? accountStore,
  }) : identity = LivefireIdentity(
          nodeUrl: Uri.parse(nodeUrl),
          httpClient: httpClient,
          store: accountStore,
        ) {
    rooms = LivefireRooms(identity: identity);
  }

  /// The guest identity ladder (`/ident/*`).
  final LivefireIdentity identity;

  /// Room joining from typed invitations.
  late final LivefireRooms rooms;
}
