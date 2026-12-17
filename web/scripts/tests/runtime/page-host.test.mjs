// An artifact's page posts to the chat as the person, so the window holds
// what it sends past a few a minute. The page says whether a click is behind
// a message, and it can say so every time, so that claim must not open the
// guard. Compile the real PageHost and stub its HTTP calls.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const apiURL = moduleURL(`
  export class ApiError extends Error {}
  export const sent = [];
  export async function sendMessage(session, id, text) { sent.push({ session, text }); }
  export async function getArtifact() { throw new Error('not used'); }
  export function uuidv7() { return 'id'; }
`);
const tieURL = moduleURL('export const selection = { current: null };');
const api = await import(apiURL);
const source = await readFile(
  new URL('../../../src/lib/runtime/artifacts.svelte.ts', import.meta.url),
  'utf8',
);
let code = compileModule(stripTypeScriptTypes(source, { mode: 'transform' }), {
  filename: 'artifacts.svelte.js',
  generate: 'client',
}).js.code;
code = code.replace(/from (['"])(.*?)\1/g, (_, _quote, path) => {
  const stub = { '../api': apiURL, './tie.svelte': tieURL }[path];
  return `from ${JSON.stringify(stub ?? import.meta.resolve(path))}`;
});
const { PageHost } = await import(moduleURL(code));
// The gateway's test reads the same limit (cli/internal/webui/server_test.go).
const limit = JSON.parse(
  await readFile(
    new URL(
      '../../../../test/fixtures/artifact-message-limit.json',
      import.meta.url,
    ),
    'utf8',
  ),
);

test('every message a page sends counts against the guard', async (t) => {
  t.mock.timers.enable({ apis: ['Date'], now: 1_000_000 });
  const answers = [];
  let onAnswer = null;
  const page = {
    postMessage: (message) => {
      answers.push(message);
      onAnswer?.();
    },
  };
  const host = new PageHost(
    () => ({ contentWindow: page }),
    () => ({ title: 'board', version: 1, session: 's1', theme: 'dark' }),
  );
  const say = (id) =>
    new Promise((resolve, reject) => {
      const missed = setImmediate(() => {
        onAnswer = null;
        reject(new Error(`no reply for message ${id}`));
      });
      onAnswer = () => {
        clearImmediate(missed);
        onAnswer = null;
        resolve();
      };
      host.receive({
        source: page,
        data: {
          jsonrpc: '2.0',
          id,
          method: 'ui/message',
          params: {
            gesture: true,
            content: [{ type: 'text', text: `m${id}` }],
          },
        },
      });
    });
  for (let id = 1; id <= limit.messages + 1; id++) {
    await say(id);
  }
  assert.equal(api.sent.length, limit.messages);
  assert.deepEqual(
    answers
      .filter((answer) => answer.error)
      .map((answer) => [answer.id, answer.error.code]),
    [[limit.messages + 1, -32001]],
  );
  assert.equal(host.held.length, 1);
  await host.release();
  assert.equal(api.sent.length, limit.messages + 1);
  assert.match(
    api.sent[limit.messages].text,
    new RegExp(`m${limit.messages + 1}$`),
  );
  assert.equal(host.held.length, 0);
  // The burst went out at one instant. A millisecond before its window
  // ends, a message is still held; at the end, the page may send again.
  t.mock.timers.tick(limit.window_ms - 1);
  await say(limit.messages + 2);
  assert.equal(api.sent.length, limit.messages + 1);
  assert.equal(host.held.length, 1);
  assert.equal(answers.at(-1).error?.code, -32001);
  host.discard();
  t.mock.timers.tick(1);
  await say(limit.messages + 3);
  assert.equal(api.sent.length, limit.messages + 2);
  assert.equal(host.held.length, 0);
});
