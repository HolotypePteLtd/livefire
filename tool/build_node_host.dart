import 'dart:io';

import 'compile_js.dart';

/// Produce the Node ESM launcher and bind SDK-provided APIs to compiled Dart.
Future<void> buildNodeHost(
  Directory root, {
  String extraArguments = '',
  required String imports,
  required String bindingName,
  required int port,
}) async {
  await compileJsModule(
    root,
    'tool/selfhost.dart',
    'selfhost.mjs',
    imports:
        '''
import { createServer } from "node:http";
import { readFileSync, readdirSync, createReadStream } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import { DatabaseSync } from "node:sqlite";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { resolve, extname, sep } from "node:path";
import { fileURLToPath } from "node:url";
$imports
''',
    exports:
        '''
export const $bindingName = runtime.__livefireModule({
  createServer, readFileSync, readdirSync, createReadStream, stat,
  openDatabase: (filename) => new DatabaseSync(filename),
  collectArguments: (bind) => (...values) => bind(values),
  readTextSync: (filename) => readFileSync(filename, "utf8"),
  readText: (filename) => readFile(filename, "utf8"),
  toWeb: (stream) => Readable.toWeb(stream),
  fromWeb: (stream) => Readable.fromWeb(stream),
  pipeline, resolve, extname, sep, publicFetch,
}, fileURLToPath(new URL("../", import.meta.url))$extraArguments);
''',
  );
  await File('${root.path}/selfhost.mjs').writeAsString('''
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { $bindingName } from "./build/selfhost.mjs";

export { $bindingName };
if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url)
  $bindingName(process.env).listen(Number(process.env.PORT ?? $port), process.env.LISTEN_HOST ?? "127.0.0.1");
''');
}
