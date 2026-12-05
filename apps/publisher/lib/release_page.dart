import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:web/web.dart' as web;

@JS('WebAssembly.validate')
external bool _validWasm(JSUint8Array module);

extension type DraftHooks(JSObject _) implements JSObject {
  external JSPromise<JSObject> authorize(JSString? owner);
  external JSObject lockDraft();
  external void begin(JSString did);
  external bool active(JSObject original);
  external void finish(JSObject release);
  external void done();
}

class ReleasePage {
  ReleasePage(this.gateway, this.client, this.publisher);
  final Uri gateway;
  final http.Client client;
  final ReleasePublisher Function() publisher;
  final folder =
      web.document.getElementById('buildFolder')! as web.HTMLInputElement;
  final entry =
      web.document.getElementById('buildEntry')! as web.HTMLSelectElement;
  final summary = web.document.getElementById('buildSummary')!;
  final upload =
      web.document.getElementById('uploadBuild')! as web.HTMLButtonElement;

  void bind(DraftHooks hooks) {
    ReleaseBuild? selection;
    var generation = 0;
    folder.onchange = ((web.Event _) {
      final selected = ++generation;
      selection = null;
      entry.length = 0;
      upload.disabled = true;
      Future<void> inspect() async {
        final files = folder.files;
        if (files == null || files.length == 0) return;
        final source = <ReleaseFile>[];
        for (var i = 0; i < files.length; i++) {
          final file = files.item(i)!;
          final path = file.webkitRelativePath;
          if (!path.contains('/')) {
            throw const FormatException(
              'Choose the built browser game folder.',
            );
          }
          source.add(
            ReleaseFile(
              path.substring(path.indexOf('/') + 1),
              file.size,
              () async {
                return (await file.arrayBuffer().toDart).toDart.asUint8List();
              },
            ),
          );
        }
        final build = await inspectRelease(
          source,
          validateModule: (bytes) {
            if (!_validWasm(bytes.toJS)) {
              throw const FormatException(
                'The worker contains invalid WebAssembly.',
              );
            }
          },
        );
        if (build.services.isNotEmpty) {
          await hostServices(client, gateway, build.services);
        }
        if (generation != selected) return;
        selection = build;
        for (final path in build.pages) {
          final option =
              web.document.createElement('option') as web.HTMLOptionElement
                ..text = path
                ..value = path;
          entry.add(option);
        }
        entry.value = build.entry;
        final report = build.report();
        final size = ((report['bytes'] as int) / 1048576).toStringAsFixed(2);
        final operations = build.worker?['operations'] as Json?;
        summary.textContent =
            "${report['files']} files (${report['publisherFiles']} code files on your PDS, "
            "${report['hostedAssets']} assets on Livefire) · $size MiB. "
            "${build.services.isEmpty ? '' : "Uses ${build.services.join(', ')} on Livefire. "}"
            "${operations == null ? '' : _policy(operations)}Uploaded previews are public.";
        upload.disabled = false;
      }

      unawaited(
        inspect().catchError((Object error) {
          if (generation == selected) summary.textContent = message(error);
        }),
      );
    }).toJS;
    folder.disabled = false;
    upload.onclick = ((web.Event _) {
      final build = selection;
      if (upload.disabled || build == null) return;
      upload.disabled = folder.disabled = entry.disabled = true;
      Future<void> send() async {
        try {
          final draft = hooks.lockDraft();
          final who = await hooks
              .authorize(draft.getProperty<JSString?>('owner'.toJS))
              .toDart;
          final did = who.getProperty<JSString>('did'.toJS);
          if (!who.getProperty<JSBoolean>('canWritePds'.toJS).toDart) {
            throw const PublishingException(
              'Repository access is unavailable.',
            );
          }
          hooks.begin(did);
          final live = publisher();
          if (live.repo.did != did.toDart) {
            throw const PublishingException('The publisher account changed.');
          }
          final key = draft.getProperty<JSString>('key'.toJS).toDart;
          final previous =
              draft.getProperty<JSObject?>('hosted'.toJS) ??
              draft.getProperty<JSObject?>('publishedBuild'.toJS);
          final ref = previous?.getProperty<JSObject?>('ref'.toJS);
          final release = await live.preview(
            build.withEntry(entry.value),
            key,
            ref == null
                ? null
                : {
                    'uri': ref.getProperty<JSString>('uri'.toJS).toDart,
                    'cid': ref.getProperty<JSString>('cid'.toJS).toDart,
                  },
            (note) => summary.textContent = note,
          );
          if (!hooks.active(draft)) {
            throw const PublishingException(
              'Reopen the original draft before attaching this build.',
            );
          }
          hooks.finish(
            {
                  'key': release['release'],
                  'hasWorker': build.worker != null,
                  'ref': release['ref'],
                  'preview': release['preview'],
                  'url': release['playUrl'],
                }.jsify()
                as JSObject,
          );
          summary.textContent =
              'Build uploaded. Open the preview before publishing.';
        } catch (error) {
          summary.textContent = 'Upload incomplete. ${message(error)}';
        } finally {
          hooks.done();
          folder.disabled = entry.disabled = false;
          upload.disabled = selection == null;
        }
      }

      unawaited(send());
    }).toJS;
  }

  Future<void> download(String payload) async {
    final data = object(jsonDecode(payload));
    final zip = Archive();
    final files = await downloadBuild(
      client,
      gateway,
      object(data['ref']),
      (name) => summary.textContent = 'Downloading $name…',
    );
    for (final file in files.entries) {
      zip.addFile(ArchiveFile(file.key, file.value.length, file.value));
    }
    final archive = Uint8List.fromList(ZipEncoder().encode(zip, level: 0));
    final blob = web.Blob(
      [archive.toJS].toJS,
      web.BlobPropertyBag(type: 'application/zip'),
    );
    final url = web.URL.createObjectURL(blob);
    final name = (data['name'] as String).replaceAll(
      RegExp(r'[^a-zA-Z0-9._-]+'),
      '-',
    );
    final link = web.document.createElement('a') as web.HTMLAnchorElement
      ..href = url
      ..download = '${name.isEmpty ? 'game' : name}.zip';
    link.click();
    Timer(const Duration(seconds: 30), () => web.URL.revokeObjectURL(url));
    summary.textContent = 'Release downloaded.';
  }

  String _policy(Json operations) {
    final details = operations.entries.map((operation) {
      final policy = object(operation.value);
      final callers = (policy['callers'] as List).join(', ');
      final caps = policy['capabilities'] as List;
      return '${operation.key} ($callers)${caps.isEmpty ? '' : ' uses ${caps.join(', ')}'}';
    });
    return '${details.join('. ')}. ';
  }
}
