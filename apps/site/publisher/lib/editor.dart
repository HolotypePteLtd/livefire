import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:web/web.dart' as web;

import 'account.dart';
import 'browser_ui.dart';
import 'release_page.dart';

class PublisherEditor implements DraftHooks {
  PublisherEditor({
    required this.account,
    required this.node,
    required this.gateway,
    required this.releasePage,
    required this.repository,
    required this.publish,
    required this.unpublish,
  });

  final PublisherAccounts account;
  final Uri node, gateway;
  final ReleasePage releasePage;
  final ReleaseRepository Function() repository;
  final Future<Json> Function(Json) publish, unpublish;

  static const _fields = ['name', 'tagline', 'url', 'tags'];
  static const _images = {'image/webp', 'image/jpeg', 'image/png'};
  late Json _draft;
  var _busy = false, _connected = false, _directoryReady = false;
  var _generation = 0;
  String? _reviewOwner;
  String? _cursor;

  String get _prefix => 'livefire.listing.${node.origin}|';
  bool get _hostedDirectory =>
      !{'localhost', '127.0.0.1', '::1'}.contains(node.host);
  String _text(String name) => _draft[name] as String? ?? '';
  Json? get _hosted => _draft['hosted'] as Json?;
  List<String> get _tags => _text('tags')
      .split(',')
      .map((tag) => tag.trim())
      .where((tag) => tag.isNotEmpty)
      .toSet()
      .toList();
  void _note(String text) => el('notice').textContent = text;
  void _on(String id, String event, FutureOr<void> Function() action) =>
      listen(el(id), event, (_) => action());

  Json _empty() => {
    'id': web.window.crypto.randomUUID(),
    'step': 'idea',
    'pitch': '',
    'multiplayer': false,
    for (final field in _fields) field: '',
    'owner': account.current.did,
  };

  Uri? get _playUrl {
    final url = Uri.tryParse(_text('url'));
    return url?.scheme == 'https' &&
            url!.host.isNotEmpty &&
            url.userInfo.isEmpty
        ? url
        : null;
  }

  List<Json> _saved() {
    final storage = web.window.localStorage;
    final drafts = <Json>[];
    for (var i = 0; i < storage.length; i++) {
      final key = storage.key(i);
      if (key == null || !key.startsWith(_prefix)) continue;
      try {
        final input = object(jsonDecode(storage.getItem(key)!));
        if (input['owner'] == null || input['owner'] == account.current.did) {
          drafts.add(input);
        }
      } catch (_) {
        // An unreadable draft stays in browser storage.
      }
    }
    return drafts;
  }

  String _draftName(Json draft) {
    final name = draft['name'] as String? ?? '';
    final pitch = draft['pitch'] as String? ?? '';
    if (name.isNotEmpty) return name;
    return pitch.isEmpty
        ? 'Untitled draft'
        : pitch.substring(0, pitch.length.clamp(0, 45));
  }

  void _library() {
    final drafts = _saved();
    if (!drafts.any((d) => d['id'] == _draft['id'])) drafts.add(_draft);
    replaceChildren(el('drafts'), [
      for (final item in drafts)
        web.HTMLOptionElement()
          ..text = _draftName(item)
          ..value = item['id'] as String,
    ]);
    el('drafts').value = _text('id');
  }

  bool _persist() {
    try {
      _draft['owner'] ??= account.current.did;
      web.window.localStorage.setItem(
        _prefix + _text('id'),
        jsonEncode(_draft),
      );
      el('saved').textContent = 'Saved in this browser.';
      _library();
      return true;
    } catch (_) {
      el('saved').textContent =
          'Browser storage is full or disabled. Changes have not been saved.';
      return false;
    }
  }

  void _display() {
    final title = _text('name').trim();
    el('previewName').textContent = title.isEmpty ? 'Your game' : title;
    el('previewTagline').textContent = _text('tagline');
    el('domain').textContent = _playUrl?.host ?? 'Play URL';
    el('initial').textContent = title.isEmpty
        ? '◇'
        : title.substring(0, 1).toUpperCase();
    final image = el('image'),
        cover = (_draft['art'] ?? _draft['artUrl']) as String?;
    image.isHidden = el('clearArt').isHidden = cover == null;
    if (cover == null) {
      image.removeAttribute('src');
    } else {
      image.src = cover;
    }
    replaceChildren(el('chips'), [
      for (final tag in _tags.take(8))
        web.document.createElement('span')..textContent = tag,
    ]);
  }

  void _show(String step) {
    _generation++;
    _connected = _directoryReady = false;
    _reviewOwner = null;
    for (final id in ['idea', 'details', 'review', 'result']) {
      el(id).isHidden = id != step;
    }
    final idea = step == 'idea',
        title = idea ? 'Create a game' : 'Publish a game';
    el('title').textContent = title;
    web.document.title = '$title · Livefire';
    el('intro').textContent = idea
        ? 'Describe the game you want to make and get a starter prompt for your coding agent.'
        : 'Upload your browser game, try it, and publish a link. You can also list a game you already host.';
    el('briefPanel').isHidden = !idea;
    el('listingPreview').isHidden = idea;
    el('previousBuild').isHidden =
        step != 'details' || _draft['previousBuild'] == null;
    el('toIdea').isHidden = step != 'details' || _draft['cid'] != null;
    el('retry').isHidden = true;
    el('panelTitle').textContent = {
      'idea': 'Start with an idea',
      'details': 'Game listing',
      'review': 'Review your listing',
      'result': 'Publication status',
    }[step];
    el('phase').textContent = {
      'idea': 'Idea',
      'details': _draft['cid'] == null ? 'Draft' : 'Editing',
      'review': 'Review',
      'result': 'Written to repository',
    }[step];
    el('publicLink').isHidden = true;
    el('publish').disabled = true;
    el('played').checked = false;
    _note('');
  }

  void _load(Json draft) {
    _draft = draft;
    el('buildFolder').value = '';
    el('buildEntry').textContent = '';
    el('buildSummary').textContent = '';
    el('uploadBuild').disabled = true;
    _showPreview(_hosted);
    el('pitch').value = _text('pitch');
    el('multiplayer').checked = draft['multiplayer'] == true;
    _renderBrief();
    for (final id in _fields) {
      el(id).value = _text(id);
    }
    el('art').value = '';
    final state = web.window.history.state.dartify();
    web.window.history.replaceState(
      {if (state is Map) ...state, 'livefireDraft': draft['id']}.jsify(),
      '',
    );
    _library();
    _display();
    if (draft['cid'] != null && draft['dirty'] != true) {
      _result();
    } else {
      _show(draft['step'] == 'idea' ? 'idea' : 'details');
    }
  }

  void _showPreview(Json? release) {
    el('downloadRelease').isHidden = el('buildPreview').isHidden =
        release == null;
    if (release != null) el('buildPreview').href = release['preview'] as String;
  }

  void _edit() {
    _show('details');
    el('panelTitle').focus();
  }

  void _change() {
    _draft['dirty'] = true;
    _persist();
    _display();
  }

  String _prompt() {
    final idea = _text('pitch').trim();
    if (idea.isEmpty) return '';
    final firstPlay = _draft['multiplayer'] == true
        ? 'Make the first round playable by two people in two local browser tabs. Use the Livefire SDK where it fits. Its examples and agent docs are at ${Uri.base.resolve('/llms.txt')}.'
        : 'Make a single-player browser prototype with one complete playable round.';
    return [
      'Build a browser game with me.',
      idea,
      firstPlay,
      'Export a folder with index.html, relative asset paths, and all scripts and images. For shared turn-based state the hosted player provides livefire.newRoom(), readRoom(id) and writeRoom(id,version,state).',
      'Implement the first version in this folder and start a local preview. Tell me where to open it, the controls, and one thing to try. Let me play it before adding more features.',
    ].join('\n\n');
  }

  void _renderBrief() {
    final prompt = _prompt();
    el('briefText').textContent = prompt.isEmpty
        ? 'Your idea and the instructions for your coding agent will appear here.'
        : prompt;
    el('copyBrief').disabled = prompt.isEmpty;
  }

  void _saveIdea() {
    _draft['pitch'] = el('pitch').value;
    _draft['multiplayer'] = el('multiplayer').checked;
    _renderBrief();
    _persist();
    _note('');
  }

  Future<void> _cover() async {
    final file = (el('art') as web.HTMLInputElement).files?.item(0);
    if (file == null) return;
    if (!_images.contains(file.type) || file.size > 256 * 1024) {
      el('art').value = '';
      _note('Choose a PNG, JPEG or WebP of 256 KiB or less.');
      return;
    }
    final original = _draft;
    try {
      final reader = web.FileReader();
      final result = Completer<String>();
      reader.onload = ((web.Event _) => result.complete(
        (reader.result as JSString).toDart,
      )).toJS;
      reader.onerror = ((web.Event _) => result.completeError(
        StateError('Could not read the cover.'),
      )).toJS;
      reader.readAsDataURL(file);
      final image = await result.future;
      if (identical(original, _draft)) {
        _draft['art'] = image;
        _change();
        _note('');
      }
    } catch (_) {
      _note('The cover could not be read. Choose the file again.');
    }
  }

  void _lockAccount(bool locked) {
    for (final id in ['accountOut', 'changePublisher', 'linkLogin']) {
      el(id).disabled = locked;
    }
    el('publisherChoice').inert = el('publishedLibrary').inert = locked;
  }

  void _lock(bool locked) {
    _lockAccount(locked);
    _busy = locked;
    for (final id in [
      'drafts',
      'newGame',
      'publish',
      'back',
      'edit',
      'remove',
      'verify',
      'played',
      'retry',
    ]) {
      el(id).disabled = locked;
    }
    el('publish').disabled = locked || !_connected || !el('played').checked;
  }

  Future<Json?> _directory(String path, {bool sync = false}) async {
    final endpoint = _hostedDirectory
        ? path.replaceFirst('/v1/games', '/api/games')
        : node.resolve(path).toString();
    final response = await web.window
        .fetch(
          endpoint.toJS,
          web.RequestInit(
            method: sync && _hostedDirectory ? 'POST' : 'GET',
            cache: 'no-store',
            signal: web.AbortSignal.timeout(6500),
          ),
        )
        .toDart;
    if (response.status == 404 && path.startsWith('/v1/games/')) return null;
    if (!response.ok) throw const PublishingException('Directory unavailable');
    return object(jsonDecode((await response.text().toDart).toDart));
  }

  Future<void> _review() async {
    _show('review');
    el('panelTitle').focus();
    final target = _hosted?['preview'] as String? ?? _playUrl!.toString();
    el('testUrl')
      ..href = target
      ..textContent = target;
    el('owner').textContent = 'Checking the games hub…';
    final sequence = _generation;
    try {
      if ((await _directory('/v1/games?limit=1'))?['items'] is! List) {
        throw const PublishingException('Directory unavailable');
      }
    } catch (_) {
      if (sequence != _generation) return;
      el('owner').textContent = 'Publisher connection pending';
      _note(
        'The public directory is unavailable. Your draft is saved here. Retry when the hub is online.',
      );
      el('retry').isHidden = false;
      return;
    }
    if (sequence != _generation) return;
    _directoryReady = true;
    _reviewAccount(account.current);
  }

  void _reviewAccount(PublisherIdentity who) {
    if (!_directoryReady) return;
    _connected = _draft['owner'] == null || who.did == _draft['owner'];
    _reviewOwner = _connected ? who.did : null;
    el('owner').textContent = _connected
        ? '@${who.handle.isEmpty ? who.did : who.handle} · ${who.did}'
        : 'Sign in as the owner of this listing (${_draft['owner']}).';
    el('publish').textContent = _draft['cid'] == null
        ? 'Publish game'
        : 'Publish changes';
    el('publish').disabled = _busy || !_connected || !el('played').checked;
  }

  Future<void> _reviewForm(web.Event event) async {
    event.preventDefault();
    final name = _text('name').trim();
    final checks = {
      'name': name.isEmpty || utf8.encode(name).length > 64
          ? 'Enter a name of 1–64 UTF-8 bytes.'
          : '',
      'tagline': utf8.encode(_text('tagline')).length > 160
          ? 'Shorten the tagline to 160 UTF-8 bytes.'
          : '',
      'url': _playUrl == null
          ? 'Enter a public HTTPS URL without embedded credentials.'
          : '',
      'tags': _tags.length > 8 || _tags.any((tag) => tag.length > 24)
          ? 'Use up to eight tags, each 24 characters or fewer.'
          : '',
    };
    for (final entry in checks.entries) {
      el(entry.key).setCustomValidity(entry.value);
    }
    if (_playUrl == null) {
      _note('Upload your game folder or enter its existing HTTPS address.');
      return;
    }
    if ((el('details') as web.HTMLFormElement).reportValidity() && _persist()) {
      await _review();
    }
  }

  Json _payload() {
    final art = _draft['art'] as String?;
    return {
      'name': _text('name').trim(),
      'tagline': _text('tagline').trim(),
      'playUrl': _playUrl.toString(),
      'tags': _tags,
      'icon': art == null
          ? null
          : {
              'mimeType': art.substring(5, art.indexOf(';')),
              'base64': art.split(',')[1],
            },
      'editCard': true,
      'keepIcon': _draft['keepIcon'] == true && art == null,
      'rkey': _draft['key'],
      'expectedCid': _draft['cid'],
      'build': _hosted?['ref'],
    };
  }

  Future<void> _publish() async {
    if (_busy || !_connected || !el('played').checked) return;
    _lock(true);
    _note('Writing the listing to your repository…');
    try {
      final did = authorize((_draft['owner'] as String?) ?? _reviewOwner);
      if (did != _reviewOwner) {
        throw const PublishingException(
          'Sign in to the account that owns this listing.',
        );
      }
      _draft['owner'] = did;
      _draft['key'] ??= tid();
      if (!_persist()) {
        throw const PublishingException(
          'Allow browser storage to keep the listing address for retries.',
        );
      }
      final written = await publish(_payload());
      if (_draft['publishedBuild']?['ref']?['cid'] != _hosted?['ref']?['cid']) {
        _draft['previousBuild'] = _draft['publishedBuild'];
        _draft['publishedBuild'] = _hosted;
      }
      _draft.addAll({
        'cid': written['cid'],
        'uri': written['uri'],
        'dirty': false,
      });
      _persist();
      _result();
    } catch (error) {
      _note('Publication could not be confirmed. ${message(error)}');
    } finally {
      _lock(false);
    }
  }

  late final _waiting =
      'Your repository has saved this revision. Waiting for the public directory to index it.';

  Future<void> _verify() async {
    final sequence = ++_generation;
    final path =
        '/v1/games/${Uri.encodeComponent(_text('owner'))}/${Uri.encodeComponent(_text('key'))}';
    el('verify').disabled = true;
    el('publicLink').isHidden = true;
    el('phase').textContent = 'Written to repository';
    el('resultText').textContent = _waiting;
    for (final delay in [0, 750, 1500, 3000]) {
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
      if (sequence != _generation) return;
      try {
        final game = (await _directory(
          path,
          sync: account.current.external,
        ))?['game'];
        if (sequence != _generation) return;
        if (game?['cid'] == _draft['cid'] && game?['uri'] == _draft['uri']) {
          el('phase').textContent = 'Listed';
          el('resultText').textContent =
              'Your game is visible in the public directory.';
          el('publicLink')
            ..href = el('hubLink').href
            ..isHidden = false;
          break;
        }
      } catch (_) {
        break;
      }
    }
    if (sequence == _generation) el('verify').disabled = false;
  }

  void _result() {
    _show('result');
    el('uri').textContent = _text('uri');
    el('playGame').href = _playUrl.toString();
    el('resultText').textContent = _waiting;
    unawaited(_verify());
  }

  Future<void> _remove() async {
    if (_busy || _draft['key'] == null) return;
    _lock(true);
    _generation++;
    try {
      final who = account.authorize(
        (_draft['owner'] as String?) ?? _reviewOwner,
      );
      if (who.did != _draft['owner']) {
        throw const PublishingException(
          'Sign in to the account that owns this listing.',
        );
      }
      await unpublish({'rkey': _draft['key'], 'expectedCid': _draft['cid']});
      if (who.external && _hostedDirectory) {
        try {
          await _directory(
            '/v1/games/${Uri.encodeComponent(who.did)}/${_text('key')}',
            sync: true,
          );
        } catch (_) {
          // The directory can catch up after the record is removed.
        }
      }
      _draft.addAll({
        'cid': null,
        'uri': null,
        'key': null,
        'owner': account.current.did,
        'previousBuild': null,
        'publishedBuild': null,
        'dirty': true,
      });
      if (_draft.remove('hosted') != null) {
        _draft['url'] = el('url').value = '';
        _showPreview(null);
      }
      _persist();
      _edit();
      _note(
        'Listing removed from your repository. The directory will follow. Your draft is still here.',
      );
    } catch (error) {
      _note(message(error));
    } finally {
      _lock(false);
    }
  }

  void _loadListing(PublisherIdentity who, Json row) {
    if (!identical(who, account.current)) return;
    final key = row['key'] as String;
    final value = object(row['value']);
    final stored = _saved()
        .where((d) => d['owner'] == who.did && d['key'] == key)
        .firstOrNull;
    if (stored?['dirty'] == true) {
      _load(stored!);
      _edit();
      _note('Opened your local edits.');
      return;
    }
    final draft = {
      ..._empty(),
      if (stored != null) 'id': stored['id'],
      'step': 'listing',
      'owner': who.did,
      'key': key,
      'cid': row['cid'],
      'uri': row['uri'],
      'name': value['name'],
      'tagline': value['tagline'] ?? '',
      'tags': (value['tags'] as List? ?? []).join(', '),
      'url': row['url'],
      'keepIcon': value['icon'] != null,
    };
    final icon = value['icon'];
    final cid = icon?['ref']?[r'$link'];
    if (cid is String && _images.contains(icon?['mimeType'])) {
      draft['artUrl'] = who.pds
          .resolve('/xrpc/com.atproto.sync.getBlob')
          .replace(queryParameters: {'did': who.did, 'cid': cid})
          .toString();
    }
    final buildBase = 'at://${who.did}/$buildCollection/';
    final uri = value['build']?['uri'];
    if (uri is String &&
        uri.startsWith(buildBase) &&
        value['build']?['cid'] != null) {
      final build = uri.substring(buildBase.length);
      if (buildKey.hasMatch(build) &&
          draft['url'] == gameUrl(gateway, 'g', who.did, key).toString()) {
        draft['hosted'] = draft['publishedBuild'] = {
          'ref': value['build'],
          'url': draft['url'],
          'preview': gameUrl(
            gateway,
            'b',
            who.did,
            build,
          ).resolve('preview/$key/').toString(),
        };
      }
    }
    _load(draft);
    _persist();
    _edit();
  }

  Future<void> _published(bool more) async {
    final who = account.current;
    final status = el('publishedStatus'), list = el('publishedList');
    if (!more) {
      _cursor = null;
      list.textContent = '';
    }
    el('publishedLoad').disabled = true;
    el('publishedMore').isHidden = true;
    status.textContent = 'Reading your game listings…';
    try {
      final page = await repository().listings(cursor: _cursor);
      if (!identical(who, account.current)) return;
      for (final row in page['records'] as List) {
        final item = web.document.createElement('li');
        final button = web.HTMLButtonElement()
          ..className = 'text'
          ..textContent = row['value']['name'] as String;
        listen(button, 'click', (_) => _loadListing(who, object(row)));
        item.appendChild(button);
        list.appendChild(item);
      }
      _cursor = page['cursor'] as String?;
      el('publishedMore').isHidden = _cursor == null;
      status.textContent = list.childElementCount > 0
          ? 'Choose a listing to edit.'
          : 'You have no published games yet.';
    } catch (error) {
      if (identical(who, account.current)) status.textContent = message(error);
    } finally {
      el('publishedLoad').disabled = false;
    }
  }

  Future<void> _download() async {
    final hosted = _hosted;
    if (hosted == null) return;
    el('downloadRelease').disabled = true;
    try {
      await releasePage.download(
        jsonEncode({'ref': hosted['ref'], 'name': _text('name')}),
      );
    } catch (error) {
      el('buildSummary').textContent = message(error);
    } finally {
      el('downloadRelease').disabled = false;
    }
  }

  @override
  String authorize(String? owner) => account.authorize(owner).did;

  @override
  Json lockDraft() {
    _lockAccount(true);
    el('details').inert = true;
    el('drafts').disabled = el('newGame').disabled = el('toIdea').disabled =
        true;
    return _draft;
  }

  @override
  void begin(String did) {
    authorize(_draft['owner'] as String?);
    _draft['owner'] = did;
    _draft['key'] ??= tid();
    if (!_persist()) {
      throw const PublishingException('Save the draft before uploading.');
    }
  }

  @override
  bool active(Json original) => identical(original, _draft);

  @override
  void finish(Json release) {
    _attach(release);
  }

  void _attach(Json release) {
    _draft['hosted'] = release;
    _draft['url'] = el('url').value = release['url'] as String;
    el('url').setCustomValidity('');
    _showPreview(release);
    _change();
  }

  @override
  void done() {
    _lockAccount(false);
    el('details').inert = false;
    el('drafts').disabled = el('newGame').disabled = el('toIdea').disabled =
        false;
  }

  void mount() {
    for (final id in _fields) {
      _on(id, 'input', () {
        _draft[id] = el(id).value;
        if (id == 'url' && _hosted?['url'] != _draft['url']) {
          _draft.remove('hosted');
          _showPreview(null);
        }
        el(id).setCustomValidity('');
        _change();
      });
    }
    _on('pitch', 'input', _saveIdea);
    _on('multiplayer', 'change', _saveIdea);
    _on('copyBrief', 'click', () async {
      try {
        await web.window.navigator.clipboard.writeText(_prompt()).toDart;
        _note(
          'Prompt copied. Paste it into your coding agent to start building.',
        );
      } catch (_) {
        final range = web.document.createRange()
          ..selectNodeContents(el('briefText'));
        web.window.getSelection()
          ?..removeAllRanges()
          ..addRange(range);
        _note(
          'The prompt is selected. Copy it and paste it into your coding agent.',
        );
      }
    });
    _on('toListing', 'click', () {
      _draft['step'] = 'listing';
      _persist();
      _edit();
    });
    _on('toIdea', 'click', () {
      _draft['step'] = 'idea';
      _persist();
      _show('idea');
      el('pitch').focus();
    });
    _on('art', 'change', _cover);
    _on('clearArt', 'click', () {
      _draft['art'] = _draft['artUrl'] = null;
      _draft['keepIcon'] = false;
      el('art').value = '';
      _change();
    });
    _on('drafts', 'change', () {
      final selected = _saved()
          .where((d) => d['id'] == el('drafts').value)
          .firstOrNull;
      if (selected != null) _load(selected);
    });
    _on('newGame', 'click', () {
      _load(_empty());
      _persist();
      el('pitch').focus();
    });
    listen(el('details'), 'submit', _reviewForm);
    _on('previousBuild', 'click', () {
      final build = _draft['previousBuild'] as Json?;
      if (build == null) return;
      _attach(build);
      _note(
        'Previous build selected. Try the preview, then publish to restore it.',
      );
    });
    _on('back', 'click', _edit);
    _on('edit', 'click', _edit);
    _on('retry', 'click', _review);
    _on('played', 'change', () => _lock(false));
    _on('publish', 'click', _publish);
    _on('verify', 'click', _verify);
    _on('remove', 'click', _remove);
    _on('publishedLoad', 'click', () => _published(false));
    _on('publishedMore', 'click', () => _published(true));
    _on('downloadRelease', 'click', _download);
    final prompt = el('workerPrompt');
    prompt.value =
        'Add a Livefire ABI 1 Wasm worker to my browser game. Follow ${Uri.base.resolve('worker-guide.md')}. Ask which operations need a private API, durable progress or a public ruling. Declare who can run each operation and only the permissions it uses. Keep provider credentials in publisher bindings. Validate the built Wasm, exercise it locally, and give me the single release folder to upload.';
    _on('copyWorkerPrompt', 'click', () async {
      try {
        await web.window.navigator.clipboard.writeText(prompt.value).toDart;
        el('workerCopyStatus').textContent = 'Copied.';
      } catch (_) {
        prompt.focus();
        prompt.select();
        el('workerCopyStatus').textContent =
            'Instructions selected for copying.';
      }
    });
    releasePage.bind(this);
    el('hubLink')
      ..href = _hostedDirectory ? '/' : node.resolve('/hub/').toString()
      ..isHidden = false;
    final state = web.window.history.state.dartify();
    final active = state is Map
        ? _saved()
              .where((draft) => draft['id'] == state['livefireDraft'])
              .firstOrNull
        : null;
    final entry = Uri.base;
    if (entry.queryParameters['start'] == 'idea') {
      _load(active?['step'] == 'idea' ? active! : _empty());
      final parameters = {...entry.queryParameters}..remove('start');
      final next = entry.replace(queryParameters: parameters);
      web.window.history.replaceState(
        web.window.history.state,
        '',
        next.toString(),
      );
      el('pitch').focus();
      return;
    }
    _load(active ?? {..._empty(), 'step': 'listing'});
    el('title').focus();
  }
}
