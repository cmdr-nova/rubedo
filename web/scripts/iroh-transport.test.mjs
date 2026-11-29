// Exercise exchange failures independently of the peer-close signal.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { setImmediate } from 'node:timers/promises';

test('a hosted exchange can fail or be canceled without closing the peer', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  globalThis.window = new EventTarget();
  globalThis.location = new URL('https://hosted.test');

  const peer = Promise.withResolvers();
  const startedRead = Promise.withResolvers();
  const body = Promise.withResolvers();
  let requests = 0;
  const close = t.mock.fn(() => peer.resolve());
  const connect = t.mock.fn(async () => ({
    closed: () => peer.promise,
    close,
    request() {
      if (++requests === 1) {
        return {
          response: async () => {
            throw new Error('stream reset');
          },
          cancel() {},
        };
      }
      return {
        response: async () => JSON.stringify({ status: 200, headers: [] }),
        read() {
          startedRead.resolve();
          return body.promise;
        },
        cancel() {
          body.reject(new DOMException('Request canceled', 'AbortError'));
        },
      };
    },
    socket() {
      return {
        ready: async () => {
          throw new Error('socket refused');
        },
        close() {},
      };
    },
  }));

  const source = stripTypeScriptTypes(
    await readFile(
      new URL('../src/lib/iroh-transport.ts', import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  )
    .replace("import('#albedo-iroh-web')", 'Promise.resolve(binding)')
    .replace(
      /import .* from '.\/hosted-signers';/,
      'const readSigner = async () => ({host: "host", sign: () => {}});',
    );
  const make = new Function(
    'binding',
    source.replaceAll('export ', '') + '\nreturn IrohTransport;',
  );
  const IrohTransport = make({ default: async () => {}, connect });
  const states = [];
  const transport = new IrohTransport('credential', (state) =>
    states.push(state),
  );
  t.after(() => transport.close());
  transport.retry();
  await setImmediate();

  await assert.rejects(transport.fetch('/sessions', {}), /stream reset/);
  const response = await transport.fetch('/sessions', {});
  const reader = response.body.getReader();
  const read = reader.read();
  await startedRead.promise;
  await reader.cancel();
  assert.equal((await read).done, true);

  const socket = transport.socket('/events');
  const closed = Promise.withResolvers();
  socket.onclose = closed.resolve;
  await closed.promise;
  t.mock.timers.tick(500);
  assert.deepEqual(states, ['connected']);
  assert.equal(close.mock.callCount(), 0);
  assert.equal(connect.mock.callCount(), 1);

  peer.resolve();
  await setImmediate();
  assert.deepEqual(states, ['connected', 'offline']);
  t.mock.timers.tick(500);
  await setImmediate();
  assert.equal(connect.mock.callCount(), 2);
});
