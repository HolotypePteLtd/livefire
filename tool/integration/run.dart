import 'dart:io';

import '../compile_js.dart';
import 'worker_process.dart';

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent;
  final offline = args.contains('--offline');
  final arguments = args.where((arg) => arg != '--offline').toList();
  await dartCommand(root, ['pub', 'get', if (offline) '--offline']);
  await compileJsModule(
    root,
    'lib/main.dart',
    'checks.mjs',
    imports: '''
import assert from "node:assert/strict";
import { test } from "node:test";
import { DatabaseSync } from "node:sqlite";
import { readFileSync, mkdtempSync, cpSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import { tmpdir } from "node:os";
import { createServer as createHttpServer } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
''',
    exports: '''
const root = new URL("../../../", import.meta.url);
const nativeFetch = globalThis.fetch.bind(globalThis);
await runtime.__livefireModule({
  test, nativeFetch, env: process.env,
  assert: (method, args) => {
    try { assert[method](...args); return null; }
    catch (error) { return error.message; }
  },
  url: (input) => new URL(input),
  load: (name) => import(new URL(name, root)),
  open: (path) => new DatabaseSync(path),
  statement: (statement, method, args) => statement[method](...args),
  variadic: (fn) => (...args) => fn(args),
  currentFetch: () => globalThis.fetch,
  mockFetch: (fn) => { globalThis.fetch = fn ?? nativeFetch; },
  path: (name) => fileURLToPath(new URL(name, root)),
  tmpdir,
  readText: (path) => readFileSync(path, "utf8"),
  readBytes: (path) => readFileSync(path),
  buffer: (bytes) => Buffer.from(bytes),
  expression: (source) => Function("return (" + source + ")")(),
  mkdtempSync, cpSync, mkdirSync, writeFileSync, rmSync,
  createServer: (handle) => createHttpServer(handle),
  createSecureServer: (key, cert, handle) => createHttpsServer({
    key: readFileSync(key), cert: readFileSync(cert),
  }, handle),
  toWeb: (stream) => Readable.toWeb(stream),
  fromWeb: (stream) => Readable.fromWeb(stream),
  pipeline,
  listen: (server, scheme = "http") => new Promise((resolve, reject) => {
    server.once("error", reject).listen(0, "127.0.0.1", () => {
      server.removeListener("error", reject);
      resolve(scheme + "://127.0.0.1:" + server.address().port);
    });
  }),
  close: (server) => new Promise((resolve, reject) => {
    server.close((error) => error ? reject(error) : resolve());
  }),
  playwright: () => createRequire(new URL("tool/integration/package.json", root))("playwright"),
}, process.argv.slice(2));
''',
  );
  final browser = arguments.firstOrNull;
  final realtime = browser == 'room-player';
  final repository = root.parent.parent;
  final worker = browser == 'worker-player' || realtime
      ? await WorkerProcess.start(
          repository,
          realtime: realtime,
          offline: offline,
          wasmPath: arguments.skip(1).firstOrNull,
        )
      : null;
  try {
    final process = await Process.start(
      'node',
      [
        '${root.path}/build/checks.mjs',
        ...arguments.take(worker == null ? arguments.length : 1),
      ],
      workingDirectory: repository.path,
      environment: worker?.environment,
      mode: ProcessStartMode.inheritStdio,
    );
    exitCode = await process.exitCode;
  } finally {
    await worker?.stop();
  }
}
