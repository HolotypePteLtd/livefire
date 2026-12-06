import assert from 'node:assert';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import process from 'node:process';
import { test } from 'node:test';

import playwright from '../../../tool/integration/node_modules/playwright/index.js';

const { chromium } = playwright;

test('the generated ESM works in Chrome', async () => {
  const script = readFileSync(new URL('../build/index.js', import.meta.url), 'utf8');
  const server = createServer((request, response) => {
    if (request.url === '/sdk.js') {
      response.writeHead(200, { 'Content-Type': 'text/javascript' });
      response.end(script);
    } else if (request.url === '/v1/rooms') {
      response.writeHead(request.headers.authorization === 'Bearer fixture-key' ? 200 : 401, {
        'Content-Type': 'application/json',
      });
      response.end(JSON.stringify({ rooms: [{ roomId: 'fixture-room' }] }));
    } else {
      response.writeHead(200, { 'Content-Type': 'text/html' });
      response.end('<!doctype html><title>Livefire npm SDK test</title>');
    }
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  try {
    const { port } = server.address() as { port: number };
    const browser = await chromium.launch({ channel: process.env.CHROME_CHANNEL ?? 'chrome' });
    try {
      const page = await browser.newPage();
      await page.routeWebSocket('**/play/fixture', (socket) => {
        socket.onMessage((data) => {
          const frame = JSON.parse(String(data));
          if (frame.type === 'join') {
            socket.send(JSON.stringify({
              type: 'welcome', protocol: 1, capacity: 2, id: 'p1', resume: 'resume-fixture',
            }));
            socket.send(JSON.stringify({
              type: 'snapshot', epoch: 0, tick: 1, time: 0, players: { p1: {} },
            }));
          } else if (frame.type === 'leave') {
            socket.send(JSON.stringify({ type: 'left' }));
            socket.close();
          }
        });
      });
      await page.goto(`http://127.0.0.1:${port}`);
      const result = await page.evaluate(async () => {
        const sdk = await import(new URL('/sdk.js', location.href).href) as typeof import('livefire-sdk');
        const rooms = await sdk.admin('fixture-key', location.origin).listRooms();
        const game = await sdk.Livefire.join({
          host: location.origin,
          roomKey: 'fixture',
          name: 'Browser',
          origin: location.origin,
          socketFactory(url, { origin }) {
            if (origin !== location.origin) throw new Error('Factory lost the origin');
            return new WebSocket(url);
          },
        });
        const player = game.playerId;
        await game.close();

        const keys = await sdk.generateRecoveryKeyPair();
        const storage = sdk.indexedDbStorage('browser-test')!;
        const keystore = sdk.openKeystore({ storage, passphrase: 'fixture passphrase' });
        await keystore.save({
          ...keys, did: 'did:plc:fixture', handle: 'fixture.invalid',
          createdAt: new Date().toISOString(),
        });
        const reopened = sdk.openKeystore({
          storage: sdk.indexedDbStorage('browser-test')!,
          passphrase: 'fixture passphrase',
        });
        const wrong = sdk.openKeystore({ storage, passphrase: 'another passphrase' });
        const did = (await reopened.load())?.did;
        const rejectedWrongPassphrase = (await wrong.load()) === null;
        await reopened.clear();
        return {
          room: rooms.rooms[0]?.roomId, player, did, rejectedWrongPassphrase,
          cleared: (await reopened.load()) === null,
        };
      });
      assert.deepEqual(result, {
        room: 'fixture-room', player: 'p1', did: 'did:plc:fixture',
        rejectedWrongPassphrase: true, cleared: true,
      });
    } finally {
      await browser.close();
    }
  } finally {
    await new Promise<void>((resolve) => server.close(resolve));
  }
});
