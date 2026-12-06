import 'dart:math';

import 'package:http/http.dart' as http;
import 'hub_publisher.dart';
import 'release_http.dart';
import 'release_manifest.dart';
import 'release_repository.dart';

const ready = <String, dynamic>{'missing': <String>[], 'needsReferee': false};

Future<Json> hostServices(
  http.Client client,
  Uri gateway,
  List<String> requested,
) async {
  final result = (await readJson(
    client,
    gateway.resolve('/.well-known/livefire-hosting'),
  ))!;
  final offered = result['services'];
  if (result['service'] != 'livefire-game-gateway' || offered is! List) {
    throw const PublishingException('Could not identify the Livefire gateway.');
  }
  final missing = requested.where((name) => !offered.contains(name));
  if (missing.isNotEmpty) {
    throw PublishingException(
      'The gateway does not offer ${missing.join(', ')}.',
    );
  }
  return result;
}

Future<Json> readiness(http.Client client, Uri preview, String cid) async {
  final result = (await readJson(client, preview.resolve('readiness.json')))!;
  if (result['release'] != cid ||
      result['missing'] is! List ||
      result['needsReferee'] is! bool) {
    throw const PublishingException(
      'The preview changed. Review this release again.',
    );
  }
  return result;
}

class ReleasePublisher {
  ReleasePublisher(
    this.repo, {
    required this.gateway,
    required this.publisherOrigin,
    required this.assetDid,
    required this.client,
  });
  final ReleaseRepository repo;
  final Uri gateway, publisherOrigin;
  final String assetDid;
  final http.Client client;

  Uri previewUrl(String game, String key) =>
      gameUrl(gateway, 'b', repo.did, key).resolve('preview/$game/');

  Future<Json> _assets(ReleaseBuild build, void Function(String) note) async {
    final random = Random.secure();
    final secret = List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final plan = <Json>[];
    final names = <String, String>{};
    for (final name in build.assets) {
      final bytes = build.files[name]!;
      final cid = fileCid(bytes);
      plan.add({'path': name, 'cid': cid, 'size': bytes.length});
      names[cid] = name;
    }
    final key = tid();
    final proof = await repo.writeAssetGrant(
      key,
      record: {
        r'$type': grantCollection,
        'tokenHash': hashSecret(secret),
        'planKey': assetPlanKey(repo.did, plan),
        'expiresAt': DateTime.now()
            .toUtc()
            .add(const Duration(hours: 1))
            .toIso8601String(),
      },
    );
    Future<Json> upload(String suffix, String method, Object? body) async =>
        (await readJson(
          client,
          publisherOrigin.resolve('/api/asset-uploads$suffix'),
          method: method,
          headers: {'authorization': 'Bearer $secret'},
          body: body,
          timeout: const Duration(seconds: 90),
        ))!;
    final Json session;
    try {
      session = await upload('', 'POST', {
        'did': repo.did,
        'rkey': key,
        'files': plan,
      });
    } finally {
      try {
        await repo.writeAssetGrant(key, previous: proof['cid'] as String?);
      } catch (_) {
        /* The one-hour proof contains only a hash. */
      }
    }
    for (final cid in stringList(session['missing'], maxFiles)) {
      final name = names[cid];
      if (name == null) {
        throw const PublishingException(
          'Unexpected file requested by Livefire.',
        );
      }
      note('Uploading $name to Livefire.');
      await upload('/$cid', 'PUT', build.files[name]!);
    }
    final result = await upload('/complete', 'POST', null);
    if (!assetReference(result, assetDid)) {
      throw const PublishingException('Unexpected asset record.');
    }
    return result;
  }

  Future<Map<String, Json>> _prior(Json? reference) async {
    final prior = <String, Json>{};
    final prefix = 'at://${repo.did}/$buildCollection/';
    if (reference == null ||
        reference['uri'] is! String ||
        !(reference['uri'] as String).startsWith(prefix)) {
      return prior;
    }
    try {
      final key = (reference['uri'] as String).substring(prefix.length);
      final inventory = await readJson(
        client,
        gameUrl(gateway, 'b', repo.did, key).resolve('release.json'),
      );
      if (inventory == null || inventory['cid'] != reference['cid']) {
        return prior;
      }
      final code = (inventory['code'] as List).toSet();
      for (final raw in inventory['files'] as List) {
        final row = object(raw), blob = object(object(raw)['blob']);
        if (code.contains(row['path']) && validBlob(blob)) {
          prior[blob['ref'][r'$link'] as String] = blob;
        }
      }
    } catch (_) {
      /* The previous release is optional for upload. */
    }
    return prior;
  }

  Future<Json> preview(
    ReleaseBuild build,
    String game,
    Json? previousBuild,
    void Function(String) note,
  ) async {
    await hostServices(client, gateway, build.services);
    final manifest = <String, dynamic>{
      r'$type': buildCollection,
      'entry': build.entry,
      if (build.services.isNotEmpty) 'services': build.services,
      if (build.agent != null) 'agent': build.agent,
      if (build.worker != null) 'worker': build.worker,
      if (build.assets.isNotEmpty) 'assets': await _assets(build, note),
    };
    final prior = await _prior(previousBuild);
    final files = <Json>[];
    for (final name in build.code) {
      final bytes = build.files[name]!, cid = fileCid(build.files[name]!);
      final reused = prior[cid];
      if (reused == null) note('Uploading $name.');
      final blob = reused ?? await repo.upload(bytes);
      if (!validBlob(blob, cid: cid, size: bytes.length)) {
        throw PublishingException('Unexpected repository blob for $name.');
      }
      prior[cid] = blob;
      files.add({'path': name, 'blob': blob});
    }
    manifest['files'] = files;
    final key = manifestKey(manifest, assetDid);
    final saved = await repo.saveBuild(key, manifest);
    if (saved['uri'] != repo.uri(buildCollection, key) ||
        !validRecordCid(saved['cid']) ||
        manifestKey(object(saved['value']), assetDid) != key) {
      throw const PublishingException(
        'The repository returned an unexpected build.',
      );
    }
    final url = previewUrl(game, key);
    return _release(
      game,
      key,
      saved,
      worker: build.worker != null,
      softReadiness: true,
      url: url,
    );
  }

  Future<Json> describe(String game, String key) async {
    final url = previewUrl(game, key);
    final row = await repo.read(buildCollection, key);
    if (row == null || manifestKey(object(row['value']), assetDid) != key) {
      throw const PublishingException(
        'The publisher’s release is unavailable.',
      );
    }
    return _release(
      game,
      key,
      row,
      worker: object(row['value']).containsKey('worker'),
      url: url,
    );
  }

  Future<Json> _release(
    String game,
    String key,
    Json row, {
    required bool worker,
    required Uri url,
    bool softReadiness = false,
  }) async {
    Json report = ready;
    if (worker) {
      try {
        report = await readiness(client, url, row['cid'] as String);
      } catch (error) {
        if (!softReadiness) rethrow;
        report = {'unavailable': message(error)};
      }
    }
    return {
      'game': game,
      'release': key,
      'preview': url.toString(),
      'playUrl': gameUrl(gateway, 'g', repo.did, game).toString(),
      'ref': {'uri': row['uri'], 'cid': row['cid']},
      'readiness': report,
    };
  }

  /// Checks that the owner, release and play link agree before writing the
  /// listing. The same readiness policy applies in the browser and terminal.
  Future<PublishedRecord> publishListing(
    GameListing listing, {
    required String game,
    String? expectedCid,
    Set<String>? updatedFields,
  }) async {
    final build = listing.build;
    if (build != null) {
      final prefix = 'at://${repo.did}/$buildCollection/';
      if (!build.uri.startsWith(prefix)) {
        throw const PublishingException(
          'The selected release belongs to a different publisher.',
        );
      }
      final release = await describe(game, build.uri.substring(prefix.length));
      if (object(release['ref'])['cid'] != build.cid ||
          release['playUrl'] != listing.playUrl.toString()) {
        throw const PublishingException(
          'The release changed. Open the preview again.',
        );
      }
      _requireReadiness(release);
    }
    return _writeListing(
      listing,
      game: game,
      expectedCid: expectedCid,
      updatedFields: updatedFields,
    );
  }

  Future<PublishedRecord> _writeListing(
    GameListing listing, {
    required String game,
    String? expectedCid,
    bool createOnly = false,
    Set<String>? updatedFields,
  }) => repo.hub.publish(
    repo.credentials,
    listing,
    rkey: game,
    expectedCid: expectedCid,
    createOnly: createOnly,
    updatedFields: updatedFields,
  );

  void _requireReadiness(Json release) {
    final status = object(release['readiness']),
        missing = status['missing'] as List;
    final referee = status['needsReferee'] == true;
    if (missing.isNotEmpty || referee) {
      throw PublishingException(
        'Open the preview, sign in as publisher, and select Production under Worker credentials. '
                '${missing.isEmpty ? '' : 'Configure ${missing.join(', ')}. '}'
                '${referee ? 'Enable and approve the public match referee.' : ''}'
            .trimRight(),
        detail: release,
      );
    }
  }

  Future<Json> promote(Json draft, {String? name, String? tagline}) async {
    final game = draft['game'] as String;
    final release = await describe(game, draft['release'] as String);
    final ref = object(release['ref']);
    if (ref['cid'] != draft['cid']) {
      throw const PublishingException(
        'The release changed. Run preview again.',
      );
    }
    _requireReadiness(release);
    final current = await repo.read(catalogCollection, game);
    final value = current?['value'] as Json?;
    if (current?['cid'] != draft['previous']) {
      final stored = value?['build'] as Json?;
      if (stored?['uri'] == ref['uri'] &&
          stored?['cid'] == ref['cid'] &&
          (name == null || name == value?['name']) &&
          (tagline == null || tagline == value?['tagline'])) {
        return {'uri': current!['uri'], 'cid': current['cid'], ...release};
      }
      throw const PublishingException(
        'The listing changed after preview. Run preview again against this game ID.',
      );
    }
    final title = name ?? value?['name'];
    final subtitle = tagline ?? value?['tagline'] ?? '';
    if (title is! String ||
        title.isEmpty ||
        title.runes.length > 64 ||
        subtitle is! String ||
        subtitle.runes.length > 160) {
      throw const PublishingException(
        'Use --name (up to 64 characters) for a new game. The tagline allows 160 characters.',
      );
    }
    final written = await _writeListing(
      GameListing(
        name: title,
        tagline: subtitle,
        playUrl: Uri.parse(release['playUrl'] as String),
        build: (uri: ref['uri'] as String, cid: ref['cid'] as String),
        updatedAt: DateTime.now().toUtc(),
      ),
      game: game,
      expectedCid: current?['cid'] as String?,
      createOnly: current == null,
      updatedFields: {'name', 'tagline', 'playUrl', 'build', 'updatedAt'},
    );
    return {'uri': written.uri, 'cid': written.cid, ...release};
  }

  Future<Json> unpublish(String game, String? cid) async {
    final current = await repo.read(catalogCollection, game);
    if (current == null) return {'game': game, 'unpublished': true};
    if (cid != null && current['cid'] != cid) {
      throw const PublishingException(
        'The listing changed. Check status before unpublishing.',
      );
    }
    await repo.hub.unpublish(
      repo.credentials,
      game,
      expectedCid: current['cid'] as String,
    );
    return {
      'game': game,
      'unpublished': true,
      'uri': current['uri'],
      'build': object(current['value'])['build'],
      'detail':
          'The directory listing is removed. The release and independent repository records can remain public.',
    };
  }
}
