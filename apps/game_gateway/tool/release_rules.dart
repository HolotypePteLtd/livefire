import 'dart:convert';
import 'dart:js_interop';

import 'package:livefire_publishing/livefire_publishing.dart' as publishing;

@JS('__livefireReleaseRules')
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

  bool validDid(String did) => publishing.validDid(did);
  bool validRecordCid(String cid) => publishing.validRecordCid(cid);
  bool validBlobCid(String cid) => publishing.validBlobCid(cid);
  bool validPath(String path) => publishing.pathOK(path);
  bool validOperationName(String name) => publishing.validOperationName(name);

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
