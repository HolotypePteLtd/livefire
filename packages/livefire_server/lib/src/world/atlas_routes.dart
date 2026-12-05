part of 'world_api.dart';

typedef _AtlasUpload = ({
  String did,
  int i,
  int j,
  DateTime expiry,
  Map<String, List<double>> regions,
});

extension _PlotAtlasRoutes on WorldApi {
  Future<void> _beginAtlas(HttpRequest request, String did) async {
    final body = await _jsonBody(request);
    if (body == null) return;
    final i = _int(body, 'plotI'), j = _int(body, 'plotJ');
    final plot = await platform.worldPlotOf(did);
    if (plot == null || plot.plotI != i || plot.plotJ != j) {
      return _error(
        request,
        403,
        'not_owner',
        'Claim this plot before uploading an atlas',
      );
    }
    late Map<String, List<double>> regions;
    try {
      regions = WorldAtlas.regions(body['regions']);
    } on FormatException catch (e) {
      return _error(request, 400, 'invalid_regions', e.message);
    }
    if (!_allowBuildEvent(did)) {
      return _error(request, 429, 'rate_limited', 'Too many build requests');
    }
    final now = _now();
    final expiry = now.add(const Duration(minutes: 5));
    _atlasUploads.removeWhere((_, v) => v.did == did || !v.expiry.isAfter(now));
    final token = 'atlas_${GuestIdentityApi.generateSecret(38)}';
    _atlasUploads[token] = (
      did: did,
      i: i!,
      j: j!,
      expiry: expiry,
      regions: regions,
    );
    await _json(request, 200, {
      'uploadToken': token,
      'expiresAt': expiry.toIso8601String(),
    });
  }

  Future<void> _uploadAtlas(HttpRequest request) async {
    final header = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final token = header.startsWith('Bearer ') ? header.substring(7) : '';
    final grant = _atlasUploads[token];
    if (grant == null || !grant.expiry.isAfter(_now())) {
      return _error(request, 401, 'invalid_upload', 'Start a new atlas upload');
    }
    if (request.headers.contentType?.mimeType != 'image/png') {
      return _error(request, 415, 'invalid_type', 'Upload raw image/png');
    }
    if (_atlasWriters.length >= 4 || !_atlasWriters.add(grant.did)) {
      return _error(
        request,
        429,
        'busy',
        'Retry when the current upload finishes',
      );
    }
    try {
      _atlasUploads.remove(token);
      if (request.contentLength > WorldAtlas.maxBytes) {
        return await _refuseOversize(request, WorldAtlas.maxBytes);
      }
      final bytes = BytesBuilder(copy: false);
      final elapsed = Stopwatch()..start();
      await for (final chunk in request.timeout(const Duration(seconds: 20))) {
        if (elapsed.elapsed > const Duration(seconds: 20)) {
          throw TimeoutException('Upload timed out');
        }
        if (bytes.length + chunk.length > WorldAtlas.maxBytes) {
          return await _refuseOversize(request, WorldAtlas.maxBytes);
        }
        bytes.add(chunk);
      }
      final raw = bytes.takeBytes();
      final png = await Isolate.run(() => validateAtlasPng(raw));
      final owner = await platform.worldPlotAt(grant.i, grant.j);
      final credential = await platform.guestCredentialFor(grant.did);
      if (owner?.did != grant.did || credential == null) {
        return await _error(
          request,
          403,
          'not_owner',
          'Plot ownership changed',
        );
      }
      final session = await repoWriter.createSession(
        handle: credential.handle,
        password: cipher.decrypt(grant.did, credential.password),
      );
      if (session.did != grant.did) {
        throw const GuestRepoException('PDS account mismatch');
      }
      final blob = await repoWriter.uploadBlob(
        session.accessJwt,
        png.bytes,
        mimeType: 'image/png',
      );
      if (blob.mimeType != 'image/png' || blob.size != png.bytes.length) {
        throw const GuestRepoException(
          'PDS returned unexpected atlas metadata',
        );
      }
      final record = await repoWriter.createRecord(
        session.accessJwt,
        replace: true,
        did: grant.did,
        collection: WorldAtlas.collection,
        rkey: WorldAtlas.recordKey(grant.i, grant.j),
        record: {
          r'$type': WorldAtlas.collection,
          'plotI': grant.i,
          'plotJ': grant.j,
          'size': png.size,
          'regions': WorldAtlas.encodeRegions(grant.regions),
          'image': {
            r'$type': 'blob',
            'ref': {r'$link': blob.cid},
            'mimeType': 'image/png',
            'size': blob.size,
          },
        },
      );
      await platform.announceWorldAtlas(grant.did, grant.i, grant.j);
      await _json(request, 200, {
        'recordUri': record.uri,
        'cid': blob.cid,
        'size': png.size,
      });
    } on FormatException catch (e) {
      await _error(request, 400, 'invalid_png', e.message);
    } on TimeoutException {
      await _error(request, 408, 'timeout', 'Upload timed out');
    } finally {
      _atlasWriters.remove(grant.did);
    }
  }
}
