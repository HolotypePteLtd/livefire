import 'dart:convert';

import 'package:jaspr/dom.dart';
import 'package:jaspr/server.dart';

import 'docs_loader.dart';

var _jasprInitialized = false;

Future<String> renderSitePage(Component page) async {
  if (!_jasprInitialized) {
    Jaspr.initializeApp(useIsolates: false);
    _jasprInitialized = true;
  }
  final result = await renderComponent(page, standalone: true);
  return utf8.decode(result.body);
}

class SiteLayout extends StatelessComponent {
  const SiteLayout({
    required this.title,
    required this.description,
    required this.section,
    required this.children,
    this.scripts = const [],
    this.extraStyles = '',
  });

  final String title;
  final String description;
  final String section;
  final List<Component> children;
  final List<String> scripts;
  final String extraStyles;

  @override
  Component build(BuildContext context) {
    return Document(
      lang: 'en',
      title: '$title · Livefire',
      meta: {
        'viewport': 'width=device-width, initial-scale=1',
        'theme-color': '#faf9f6',
        'description': description,
      },
      head: [
        link(rel: 'icon', href: '/favicon.svg'),
        link(rel: 'stylesheet', href: '/styles/landing.css'),
        if (extraStyles.isNotEmpty) RawText('<style>$extraStyles</style>'),
        for (final src in scripts) script(src: src, defer: true),
      ],
      body: Component.fragment([
        a(href: '#main', classes: 'skip', [Component.text('Skip to content')]),
        header(classes: 'mast', [
          div(classes: 'frame mast-inner', [
            a(
              href: '/',
              classes: 'brand',
              attributes: {'aria-label': 'Livefire home'},
              [
                span(attributes: {'aria-hidden': 'true'}, [Component.text('✳')]),
                Component.text('Livefire'),
              ],
            ),
            nav(attributes: {'aria-label': 'Main navigation'}, [
              a(
                href: '/',
                attributes: {if (section == 'play') 'aria-current': 'page'},
                [Component.text('Play games')],
              ),
              a(
                href: '/developers/',
                attributes: {if (section == 'develop') 'aria-current': 'page'},
                [Component.text('Developers')],
              ),
              a(
                href: '/docs/',
                attributes: {if (section == 'docs') 'aria-current': 'page'},
                [Component.text('Docs')],
              ),
            ]),
            a(href: '/publish/', classes: 'top-publish', [
              Component.text('Publish a game'),
            ]),
          ]),
        ]),
        main_(
          id: 'main',
          classes: 'frame',
          attributes: {'tabindex': '-1'},
          children,
        ),
        footer([
          div(classes: 'frame footer-inner', [
            a(
              href: '/',
              classes: 'brand',
              attributes: {'aria-label': 'Livefire home'},
              [
                span(attributes: {'aria-hidden': 'true'}, [Component.text('✳')]),
                Component.text('Livefire'),
              ],
            ),
            nav(attributes: {'aria-label': 'Footer'}, [
              a(href: '/', [Component.text('Games')]),
              a(href: '/developers/', [Component.text('Developers')]),
              a(href: '/docs/', [Component.text('Docs')]),
            ]),
          ]),
        ]),
      ]),
    );
  }
}

class HomePage extends StatelessComponent {
  const HomePage({required this.directoryHtml});
  final String directoryHtml;

  @override
  Component build(BuildContext context) {
    return SiteLayout(
      title: 'Play games',
      section: 'play',
      description:
          'Find games to play on Livefire, or use Livefire to publish and build your own.',
      scripts: const ['/directory.dart.js'],
      children: [
        div(classes: 'page-intro', [
          h1([
            Component.text('Play games'),
            span(attributes: {'aria-hidden': 'true'}, [Component.text('.')]),
          ]),
          p([Component.text('Explore games published by the Livefire community.')]),
        ]),
        div(
          attributes: {'data-directory': '', 'data-rendered': '1'},
          [RawText(directoryHtml)],
        ),
        section(
          classes: 'developer-callout',
          attributes: {'aria-labelledby': 'make'},
          [
            div([
              h2(id: 'make', [Component.text('Making a game?')]),
              p([
                Component.text(
                  'Publish your browser game or add multiplayer, physics, and chat to one you’re building.',
                ),
              ]),
            ]),
            a(href: '/developers/', classes: 'button outline', [
              Component.text('Explore developer tools'),
            ]),
          ],
        ),
      ],
    );
  }
}

class DevelopersPage extends StatelessComponent {
  const DevelopersPage();

  static const _guides = [
    (
      name: 'Physics and movement',
      text:
          'Define colliders, gravity, and spawn points. Players send inputs and the room server calculates movement.',
      link: '/docs/physics-rooms/',
      action: 'Set up a physics room',
    ),
    (
      name: 'Chat and moderation',
      text:
          'Show who’s in the room, display messages, and give the host controls to kick, ban, or lock the room.',
      link: '/docs/multiplayer-server/#3-chat-and-the-player-list',
      action: 'Add room chat',
    ),
    (
      name: 'Shared state',
      text:
          'Keep scores, ready checks, and lobby settings in sync. Choose which values a player or the room leader can change.',
      link: '/docs/shared-state-rooms/',
      action: 'Sync player state',
    ),
    (
      name: 'Accounts and identity',
      text:
          'Let players join as guests or sign in with Bluesky. Use a stable player ID for profiles and moderation.',
      link: '/docs/accounts/',
      action: 'Set up player accounts',
    ),
  ];

  @override
  Component build(BuildContext context) {
    return SiteLayout(
      title: 'For developers',
      section: 'develop',
      description:
          'Publish a web build, start a game from an idea, or add Livefire multiplayer, physics, chat, and player accounts.',
      children: [
        div(classes: 'page-intro', [
          h1([
            Component.text('For developers'),
            span(attributes: {'aria-hidden': 'true'}, [Component.text('.')]),
          ]),
          p([
            Component.text(
              'Bring a finished game or build Livefire into your next one.',
            ),
          ]),
        ]),
        div(classes: 'path-grid', [
          section(classes: 'path publish-path', [
            h2([Component.text('Publish on Livefire')]),
            p([
              Component.text(
                'Sign in, upload the folder that runs your browser game, and try the preview. Publish when you’re ready to share the link.',
              ),
            ]),
            p([
              a(href: '/docs/games-hub/', [
                Component.text('Read the publishing guide'),
              ]),
              Component.text('.'),
            ]),
            div(classes: 'path-actions', [
              a(href: '/publish/', classes: 'button ink', [
                Component.text('Open publisher'),
              ]),
              a(href: '/publish/?start=idea', [
                Component.text('Start from an idea'),
              ]),
            ]),
          ]),
          section(classes: 'path sdk-path', [
            h2([Component.text('Add multiplayer')]),
            p([
              Component.text(
                'A room is where players play together. Use the Livefire SDK to add rooms, chat, or shared game state.',
              ),
            ]),
            div(classes: 'path-actions', [
              a(href: '/docs/multiplayer-server/', classes: 'button light', [
                Component.text('Multiplayer quickstart'),
              ]),
            ]),
          ]),
        ]),
        section(classes: 'tool-section', [
          h2([Component.text('Choose a feature')]),
          div(classes: 'tools', [
            for (final guide in _guides)
              article([
                h3([Component.text(guide.name)]),
                p([Component.text(guide.text)]),
                a(href: guide.link, [Component.text(guide.action)]),
              ]),
          ]),
        ]),
        section(classes: 'hosting-note', [
          h2([Component.text('Livefire docs')]),
          div([
            p([
              a(href: '/docs/', [Component.text('Learn how Livefire works')]),
              Component.text(' or open the '),
              a(href: '/docs/detailed-guide/', [
                Component.text('detailed guide'),
              ]),
              Component.text(' for configuration, APIs, and self-hosting.'),
            ]),
          ]),
        ]),
      ],
    );
  }
}

class PublisherAccountsPage extends StatelessComponent {
  const PublisherAccountsPage();

  @override
  Component build(BuildContext context) {
    return SiteLayout(
      title: 'Publisher accounts and game ownership',
      section: 'develop',
      description:
          'Choose which account owns your game, authorize publishing, and manage your listing across devices.',
      extraStyles:
          '.ownership{max-width:48rem;margin:clamp(2rem,6vw,5rem) auto;padding:0 1.25rem;line-height:1.65}'
          '.ownership h1{font-size:clamp(2.5rem,7vw,4.5rem);line-height:1.05;letter-spacing:-.05em}'
          '.ownership h2{margin-top:2rem;line-height:1.2}.ownership li{margin:.5rem 0}',
      children: [
        article(classes: 'ownership', [
          h1([Component.text('Who owns your game?')]),
          p([
            Component.text('The handle shown beside '),
            strong([Component.text('Publishing as')]),
            Component.text(
              ' is the account where Livefire will save your game. Check it before you upload. You can use your Bluesky handle or a handle from another AT Protocol provider.',
            ),
          ]),
          h2([Component.text('Use your own handle')]),
          ol([
            li([
              Component.text(
                'Open the publisher and enter your Bluesky or AT Protocol handle. A custom domain works too.',
              ),
            ]),
            li([
              Component.text(
                'Continue to your account provider and approve access to Livefire game listings, builds and file uploads.',
              ),
            ]),
            li([
              Component.text(
                'Back in Livefire, choose your built game folder, try the preview, then publish. Your account stores the game code and listing. Livefire stores separate assets such as images, fonts and audio on its own PDS.',
              ),
            ]),
          ]),
          h2([Component.text('Download a release')]),
          p([
            Component.text(
              'Open an uploaded build in the publisher and choose Download release (.zip) to save the code, assets and game configuration together.',
            ),
          ]),
          a(href: '/publish/', classes: 'button ink', [
            Component.text('Open the publisher'),
          ]),
        ]),
      ],
    );
  }
}

class DocsPage extends StatelessComponent {
  const DocsPage({required this.doc, required this.allDocs});
  final DocPage doc;
  final List<DocPage> allDocs;

  @override
  Component build(BuildContext context) {
    return SiteLayout(
      title: doc.title,
      section: 'docs',
      description: doc.description.isEmpty ? doc.title : doc.description,
      extraStyles:
          '.docs-shell{display:grid;grid-template-columns:15rem minmax(0,1fr);gap:2.5rem;padding:2rem 0 4rem}'
          '@media(max-width:820px){.docs-shell{grid-template-columns:1fr}}'
          '.docs-nav ul{list-style:none;margin:0;padding:0;display:grid;gap:.35rem}'
          '.docs-nav a{display:block;padding:.35rem .6rem;border-radius:.35rem;text-decoration:none;color:inherit}'
          '.docs-nav a[aria-current="page"]{font-weight:700;background:rgba(0,0,0,.07)}'
          '.docs-body{max-width:48rem;line-height:1.65}'
          '.docs-body pre{overflow:auto;padding:1rem;background:#171717;color:#f5f5f5;border-radius:.5rem}'
          '.docs-body code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:.9em}'
          '.docs-body table{border-collapse:collapse;width:100%;margin:1.25rem 0}'
          '.docs-body th,.docs-body td{border:1px solid rgba(0,0,0,.15);padding:.5rem .75rem;text-align:left}',
      children: [
        div(classes: 'docs-shell', [
          aside(classes: 'docs-nav', [
            nav(attributes: {'aria-label': 'Documentation'}, [
              ul([
                for (final item in allDocs)
                  li([
                    a(
                      href: item.href,
                      attributes: {
                        if (item.slug == doc.slug) 'aria-current': 'page',
                      },
                      [Component.text(item.title)],
                    ),
                  ]),
              ]),
            ]),
          ]),
          article(classes: 'docs-body', [
            h1([Component.text(doc.title)]),
            RawText(doc.html),
          ]),
        ]),
      ],
    );
  }
}
