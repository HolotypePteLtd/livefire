import 'dart:io';

import 'package:markdown/markdown.dart' as md;

class DocPage {
  DocPage({
    required this.slug,
    required this.title,
    required this.description,
    required this.html,
  });

  final String slug;
  final String title;
  final String description;
  final String html;

  String get href => slug == 'index' ? '/docs/' : '/docs/$slug/';
}

class DocsCatalog {
  DocsCatalog._(this._bySlug, this.pages);

  factory DocsCatalog.load(Directory directory) {
    final pages = <DocPage>[];
    if (directory.existsSync()) {
      final files = directory
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.md') || f.path.endsWith('.mdx'))
          .toList()
        ..sort((a, b) => a.uri.pathSegments.last.compareTo(b.uri.pathSegments.last));
      for (final file in files) {
        final name = file.uri.pathSegments.last;
        final slug = name.replaceFirst(RegExp(r'\.mdx?$'), '');
        final raw = file.readAsStringSync();
        final parsed = _parseFrontmatter(raw);
        final cleaned = _stripMdx(parsed.body);
        final html = md.markdownToHtml(
          cleaned,
          extensionSet: md.ExtensionSet.gitHubWeb,
        );
        pages.add(
          DocPage(
            slug: slug,
            title: parsed.title ?? _titleFromSlug(slug),
            description: parsed.description ?? '',
            html: html,
          ),
        );
      }
    }
    pages.sort((a, b) {
      if (a.slug == 'index') return -1;
      if (b.slug == 'index') return 1;
      return a.title.compareTo(b.title);
    });
    return DocsCatalog._({for (final p in pages) p.slug: p}, List.unmodifiable(pages));
  }

  final Map<String, DocPage> _bySlug;
  final List<DocPage> pages;

  DocPage? find(String slug) => _bySlug[slug.isEmpty ? 'index' : slug];

  String llmsIndex(String origin) {
    final buffer = StringBuffer()
      ..writeln('# Livefire')
      ..writeln()
      ..writeln('> Open-source game publishing, identity, multiplayer rooms, and Wasm workers.')
      ..writeln()
      ..writeln('## Docs');
    for (final page in pages) {
      final desc = page.description.isEmpty ? '' : ': ${page.description}';
      buffer.writeln('- [${page.title}]($origin${page.href})$desc');
    }
    return buffer.toString();
  }
}

({String? title, String? description, String body}) _parseFrontmatter(
  String raw,
) {
  final match = RegExp(r'^---\r?\n([\s\S]*?)\r?\n---\r?\n?').firstMatch(raw);
  if (match == null) return (title: null, description: null, body: raw);
  String? title, description;
  for (final line in match.group(1)!.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.startsWith('title:')) {
      title = _unquote(trimmed.substring(6).trim());
    } else if (trimmed.startsWith('description:')) {
      description = _unquote(trimmed.substring(12).trim());
    }
  }
  return (
    title: title,
    description: description,
    body: raw.substring(match.end),
  );
}

String _unquote(String value) {
  if (value.length >= 2 &&
      ((value.startsWith('"') && value.endsWith('"')) ||
          (value.startsWith("'") && value.endsWith("'")))) {
    return value.substring(1, value.length - 1);
  }
  return value;
}

String _stripMdx(String body) => body
    .replaceAll(RegExp(r"^import\s+.*?;\s*$", multiLine: true), '')
    .replaceAll(RegExp(r'<CardGrid>|</CardGrid>'), '')
    .replaceAllMapped(
      RegExp(r'<LinkCard\s+title="([^"]+)"(?:\s+description="([^"]*)")?\s+href="([^"]+)"\s*/?>'),
      (m) => '- [${m[1]}](${m[3]})${m[2]?.isNotEmpty == true ? ' — ${m[2]}' : ''}',
    );

String _titleFromSlug(String slug) => slug
    .split('-')
    .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
    .join(' ');
