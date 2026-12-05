import 'dart:convert';
import 'dart:io';

import '../../../tool/compile_js.dart';

Future<void> buildAstroConfig(Directory root) async {
  final output = Directory('${root.path}/build');
  await output.create(recursive: true);
  final config = {
    ..._config,
    'site':
        Platform.environment['SITE_URL'] ??
        Platform.environment['PUBLISHER_ORIGIN'] ??
        'https://publish.example.com',
  };
  await File('${output.path}/astro.config.mjs').writeAsString('''
import { defineConfig } from "astro/config";
import starlight from "@astrojs/starlight";
export default defineConfig({
  ...${jsonEncode(config)},
  integrations: [starlight(${jsonEncode(_starlight)})],
});
''');
  await File('${root.path}/src/content.config.ts').writeAsString('''
import { defineCollection } from 'astro:content';
import { docsLoader } from '@astrojs/starlight/loaders';
import { docsSchema } from '@astrojs/starlight/schema';

export const collections = {
  docs: defineCollection({ loader: docsLoader(), schema: docsSchema() }),
};
''');
  for (final name in ['directory', 'docs_search']) {
    final script = '${output.path}/$name.dart.js';
    await dartCommand(root, [
      'compile',
      'js',
      '--no-source-maps',
      '-O2',
      '-o',
      script,
      'web/$name.dart',
    ]);
    final dependencies = File('$script.deps');
    if (await dependencies.exists()) await dependencies.delete();
  }
}

const _config = {
  "publicDir": "./.astro/platform-public",
  "trailingSlash": "ignore",
  "redirects": {
    "/docs/concepts": "/docs/how-it-works/",
    "/docs/getting-started": "/docs/multiplayer-server/",
    "/docs/recipes/chat": "/docs/multiplayer-server/",
    "/docs/recipes/put-my-game-online": "/docs/multiplayer-server/",
    "/docs/recipes/shared-state": "/docs/shared-state-rooms/",
    "/docs/recipes/movement-game": "/docs/physics-rooms/",
    "/docs/movement-rooms": "/docs/physics-rooms/",
    "/docs/recipes/bluesky-signin": "/docs/accounts/",
  },
  "build": {"inlineStylesheets": "never"},
};
const _starlight = {
  "title": "Livefire SDK",
  "components": {"Search": "./src/components/DocsSearch.astro"},
  "description":
      "Authoritative multiplayer rooms, realtime chat and server-side physics over an open wire protocol.",
  "favicon": "/favicon.svg",
  "customCss": ["/src/styles/starlight.css"],
  "expressiveCode": {
    "styleOverrides": {
      "borderWidth": "1px",
      "borderColor": "#242B3A",
      "codeBackground": "#12151D",
      "codeForeground": "#EDF1F7",
      "codeSelectionBackground": "#2A3247",
      "gutterBorderColor": "#242B3A",
      "gutterForeground": "#74809A",
      "focusBorder": "#F5A54A",
    },
  },
  "sidebar": [
    {
      "label": "Start here",
      "items": [
        {"label": "Livefire overview", "link": "/docs/"},
        {"label": "Publish a game", "link": "/docs/games-hub/"},
        {"label": "Glossary", "link": "/docs/glossary/"},
      ],
    },
    {
      "label": "Detailed guides",
      "collapsed": true,
      "items": [
        {"label": "Detailed guide", "link": "/docs/detailed-guide/"},
        {
          "label": "Multiplayer and SDK",
          "collapsed": true,
          "items": [
            {
              "label": "Multiplayer quickstart",
              "link": "/docs/multiplayer-server/",
            },
            {"label": "How rooms work", "link": "/docs/how-it-works/"},
            {
              "label": "Shared state rooms",
              "link": "/docs/shared-state-rooms/",
            },
            {"label": "Physics rooms", "link": "/docs/physics-rooms/"},
            {
              "label": "Chat and moderation",
              "link": "/docs/multiplayer-server/#3-chat-and-the-player-list",
            },
            {"label": "Player accounts", "link": "/docs/accounts/"},
            {"label": "Identity ladder", "link": "/docs/identity-ladder/"},
          ],
        },
        {
          "label": "Self-host Livefire",
          "collapsed": true,
          "items": [
            {"label": "Self-hosting guide", "link": "/docs/self-hosting/"},
            {
              "label": "Sample installation",
              "link": "/docs/sample-installation/",
            },
            {"label": "Developer Panel", "link": "/docs/panel/"},
            {
              "label": "Where accounts live",
              "link": "/docs/where-accounts-live/",
            },
          ],
        },
        {
          "label": "API and protocol",
          "collapsed": true,
          "items": [
            {"label": "Rooms server HTTP API", "link": "/docs/api/"},
            {"label": "Wire protocol", "link": "/docs/protocol/"},
            {
              "label": "Writing a client in any language",
              "link": "/docs/protocol-clients/",
            },
            {"label": "Room templates", "link": "/docs/templates/"},
            {"label": "Identity", "link": "/docs/identity/"},
          ],
        },
        {
          "label": "For coding agents",
          "collapsed": true,
          "items": [
            {"label": "llms.txt", "link": "/llms.txt"},
            {"label": "llms-full.txt", "link": "/llms-full.txt"},
            {
              "label": "rooms-protocol.json",
              "link": "/spec/rooms-protocol.json",
            },
            {"label": "room-authority.md", "link": "/spec/room-authority.md"},
          ],
        },
      ],
    },
  ],
};
