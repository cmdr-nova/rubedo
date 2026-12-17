// A terminal's connection retry reaches the same shell; only an explicit
// restart replaces it, and only once.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const imports = new Map();
async function load(name) {
  let code = stripTypeScriptTypes(
    await readFile(
      new URL(`../../../src/lib/${name}`, import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  );
  if (name.includes('.svelte.'))
    code = compileModule(code, { filename: name, generate: 'client' }).js.code;
  const dir = name.includes('/') ? name.slice(0, name.lastIndexOf('/')) : '';
  code = code.replace(/from (['"])(.*?)\1/g, (_, _quote, path) => {
    let key = path;
    if (path.startsWith('.')) {
      const parts = (dir ? dir.split('/') : []).concat(path.split('/'));
      const out = [];
      for (const part of parts) {
        if (!part || part === '.') continue;
        if (part === '..') out.pop();
        else out.push(part);
      }
      key = out.join('/');
    }
    return `from ${JSON.stringify(imports.get(key) ?? imports.get(path) ?? import.meta.resolve(path))}`;
  });
  const url = moduleURL(code);
  imports.set(name.replace(/\.ts$/, ''), url);
  return import(url);
}

globalThis.WebSocket = { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 };
const { installApiTransport } = await load('api/transport.ts');
const clientURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/api/client.ts', import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  )
    .replace(
      "'openapi-fetch'",
      JSON.stringify(import.meta.resolve('openapi-fetch')),
    )
    .replace("'./transport'", JSON.stringify(imports.get('api/transport'))),
);
imports.set('api', clientURL);
const { PtyClient } = await load('runtime/terminals.svelte.ts');

// Every socket the client opens, with the frames it sent.
let sockets = [];
installApiTransport({
  fetch: () => Promise.reject(new Error('unused')),
  socket(path) {
    const socket = {
      path,
      sent: [],
      readyState: WebSocket.CONNECTING,
      send(data) {
        this.sent.push(data);
      },
      close() {
        this.readyState = WebSocket.CLOSED;
      },
    };
    sockets.push(socket);
    return socket;
  },
});
const current = () => sockets.at(-1);
const restarts = (socket) =>
  socket.sent.filter(
    (data) => typeof data === 'string' && JSON.parse(data).type === 'restart',
  ).length;
const replaces = (socket) =>
  new URL(socket.path, 'http://daemon').searchParams.get('restart') === 'true';

function open(socket) {
  socket.readyState = WebSocket.OPEN;
  socket.onopen?.();
  socket.onmessage?.({
    data: JSON.stringify({
      type: 'ready',
      id: 't',
      cwd: '/',
      shell: 'sh',
      cols: 80,
      rows: 24,
      state: 'running',
      history: 0,
    }),
  });
}
function drop(socket) {
  socket.readyState = WebSocket.CLOSED;
  socket.onerror?.();
  socket.onclose?.();
}

test('a retry after a failed connection attaches to the same shell', () => {
  sockets = [];
  const client = new PtyClient('t');
  client.connect();
  open(current());
  drop(current());
  assert.ok(client.error);
  client.reconnect();
  assert.equal(sockets.length, 2);
  assert.equal(replaces(current()), false);
  open(current());
  assert.equal(
    sockets.map(restarts).reduce((a, b) => a + b),
    0,
  );
  assert.equal(client.error, null);
  client.dispose();
});

// Any mix of drops, retries, and restarts asks the daemon for exactly one new
// shell per restart, and never otherwise. A restart asks over the open socket,
// or else in the address of the socket it opens next. That socket may never
// open, and then the daemon never sees the request: this counts what the
// client asks for, not shells the daemon replaced.
test('each restart asks for one new shell, whatever the connection does', () => {
  // `timer` is the automatic reconnect a drop schedules two seconds later.
  const step = fc.constantFrom('open', 'drop', 'timer', 'reconnect', 'restart');
  check(
    fc.property(fc.array(step, { maxLength: 30 }), (steps) => {
      sockets = [];
      const client = new PtyClient('t');
      client.connect();
      let asked = 0;
      for (const name of steps) {
        const socket = current();
        if (name === 'open' && socket.readyState === WebSocket.CONNECTING)
          open(socket);
        else if (name === 'drop' && socket.readyState !== WebSocket.CLOSED)
          drop(socket);
        else if (name === 'timer') client.connect();
        else if (name === 'reconnect') client.reconnect();
        else if (name === 'restart') {
          asked++;
          client.restart();
        }
      }
      const replaced =
        sockets.filter(replaces).length +
        sockets.map(restarts).reduce((a, b) => a + b, 0);
      client.dispose();
      assert.equal(replaced, asked);
    }),
    300,
  );
});
