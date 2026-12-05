import 'dart:convert';
import 'dart:js_interop';

import 'package:crypto/crypto.dart';
import 'package:livefire_hosting/livefire_hosting.dart' show hostPromise;
import 'package:livefire_publishing/livefire_publishing.dart' as publishing;

@JS('JSON.stringify')
external String _stringify(JSAny? value);

@JS('__livefireModule')
external set _moduleExports(JSObject value);

@JSExport()
class _ReleaseRules {
  JSObject get limits =>
      {
            'maxManifest': publishing.maxManifest,
            'maxBuild': publishing.maxBuild,
            'maxFile': publishing.maxFile,
          }.jsify()
          as JSObject;

  JSObject get collections =>
      {
            'collection': publishing.buildCollection,
            'catalog': publishing.catalogCollection,
            'assetCollection': publishing.assetCollection,
            'grantCollection': publishing.grantCollection,
          }.jsify()
          as JSObject;

  String get assetServiceDid => publishing.defaultAssetDid;
  String get gatewayOrigin => publishing.defaultGateway;

  String? _text(JSAny? value) =>
      value.isA<JSString>() ? (value as JSString).toDart : null;
  bool validDid(JSAny? did) => publishing.validDid(_text(did));
  bool validRecordCid(JSAny? cid) => publishing.validRecordCid(_text(cid));
  bool validBlobCid(JSAny? cid) => publishing.validBlobCid(_text(cid));
  bool validPath(JSAny? path) => publishing.pathOK(_text(path));
  bool validOperationName(JSAny? input) {
    final name = _text(input);
    return name != null && publishing.validOperationName(name);
  }

  JSAny? workerValue(JSObject value) =>
      publishing.workerDescriptor(jsonDecode(_stringify(value))).jsify();

  JSAny? collectionValues(JSObject? worker) => publishing
      .releaseCollections(
        worker == null
            ? null
            : publishing.object(jsonDecode(_stringify(worker))),
      )
      .jsify();

  JSAny? splitFiles(JSObject manifest, JSObject set, String owner) => publishing
      .checkSplitFiles(
        publishing.object(jsonDecode(_stringify(manifest))),
        publishing.object(jsonDecode(_stringify(set))),
        owner,
      )
      .jsify();

  JSAny? planValues(JSArray<JSObject> plan) =>
      publishing.assetPlan(jsonDecode(_stringify(plan))).jsify();

  JSPromise<JSString> keyForPlan(String owner, JSArray<JSObject> plan) =>
      hostPromise(() async => assetPlanKey(owner, _stringify(plan)).toJS);

  JSPromise<JSString> keyForManifest(JSObject record, [String? assetDid]) =>
      hostPromise(
        () async =>
            manifestKey(_stringify(record), assetDid ?? assetServiceDid).toJS,
      );

  String urlForGame(String kind, String did, String key, [String? origin]) =>
      gameUrl(origin ?? gatewayOrigin, kind, did, key);

  JSPromise<JSString> fileCid(JSUint8Array bytes) =>
      hostPromise(() async => publishing.fileCid(bytes.toDart).toJS);

  JSPromise<JSString> sha256Hex(JSAny? value) => hostPromise(
    () async =>
        (value.isA<JSString>()
                ? publishing.hashSecret((value as JSString).toDart)
                : sha256.convert((value as JSUint8Array).toDart).toString())
            .toJS,
  );

  String workerDescriptor(String json) =>
      jsonEncode(publishing.workerDescriptor(jsonDecode(json)));

  String releaseCollections(String worker) => jsonEncode(
    publishing.releaseCollections(publishing.object(jsonDecode(worker))),
  );

  String checkSplitFiles(String manifest, String assets, String owner) =>
      jsonEncode(
        publishing.checkSplitFiles(
          publishing.object(jsonDecode(manifest)),
          publishing.object(jsonDecode(assets)),
          owner,
        ),
      );

  String assetPlan(String files) =>
      jsonEncode(publishing.assetPlan(jsonDecode(files)));

  String assetPlanKey(String owner, String plan) =>
      publishing.assetPlanKey(owner, jsonDecode(plan));

  String manifestKey(String record, String assetDid) =>
      publishing.manifestKey(publishing.object(jsonDecode(record)), assetDid);

  String gameUrl(String origin, String kind, String did, String key) =>
      publishing.gameUrl(Uri.parse(origin), kind, did, key).toString();

  String cidOfDigest(JSUint8Array digest) =>
      publishing.fileCidFromDigest(digest.toDart);
}

void main() {
  _moduleExports = createJSInteropWrapper(_ReleaseRules());
}
