// The daemon E2E suite cannot catch a browser ignoring native_commands or retaining a failed initial read.
// Exercise the real command reader with unloaded/loaded protocol responses and transport failures.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

async function load(path, prelude = '') {
  const source = stripTypeScriptTypes((await readFile(new URL(path, import.meta.url), 'utf8')).replace(/^import .*;$/gm, ''), { mode: 'transform' });
  return import(`data:text/javascript;base64,${Buffer.from(prelude + source).toString('base64')}`);
}
const { ApiError } = await load('../src/lib/api.ts');
globalThis.__commandsApi = { ApiError };
const { catalogue, parse } = await load('../src/lib/commands.ts', 'const { ApiError } = globalThis.__commandsApi;\n');
const command = (name, permissions = ['human']) => ({ id: name, slash_name: name, description: name, arguments: [], caller_permissions: permissions, delivery: 'read' });
const page = (revision, commands, extra = {}) => ({ loaded: { revision, commands, next: null }, ...extra });
const json = (body, status = 200) => Response.json(body, { status });

test('an unloaded session offers human native commands without preparing its runtime', async (t) => {
  const rename = command('/rename');
  const fetch = t.mock.method(globalThis, 'fetch', async () => json(page(null, [], { native_commands: [rename, command('/model-only', ['model'])] })));
  assert.deepEqual(await catalogue('sleeping'), [rename]);
  assert.equal(parse(await catalogue('sleeping'), '/rename').command.slash_name, '/rename');
  assert.equal(fetch.mock.calls[0].arguments[0], '/api/sessions/sleeping/catalog?kind=commands&limit=200');
});

test('loaded commands are authoritative, even when discovery failed or the loaded list is empty', async (t) => {
  const skill = { ...command('/review'), delivery: 'input', command_id: '/review' };
  const replies = [
    page('loaded', [skill], { native_commands: [command('/disabled')], discovery_failure: { code: 'offline', detail: 'unavailable' } }),
    page('loaded-empty', [], { native_commands: [command('/disabled')] }),
  ];
  t.mock.method(globalThis, 'fetch', async () => json(replies.shift()));
  assert.deepEqual(await catalogue('ready'), [skill]);
  assert.deepEqual(await catalogue('ready'), []);
});

test('another read replaces the native menu with dynamic commands after the runtime wakes', async (t) => {
  let loaded = false;
  t.mock.method(globalThis, 'fetch', async () => json(loaded
    ? page('awake', [command('/rename'), command('/new-skill')])
    : page(null, [], { native_commands: [command('/rename')] })));
  assert.deepEqual((await catalogue('session')).map(c => c.slash_name), ['/rename']);
  loaded = true;
  assert.deepEqual((await catalogue('session')).map(c => c.slash_name), ['/rename', '/new-skill']);
});

test('paging keeps the same loaded revision and encodes the continuation', async (t) => {
  const urls = [];
  t.mock.method(globalThis, 'fetch', async (url) => {
    urls.push(url);
    return json(urls.length === 1
      ? { loaded: { revision: 'same', commands: [command('/first')], next: 'more+/' } }
      : page('same', [command('/second')]));
  });
  assert.deepEqual((await catalogue('paged')).map(c => c.slash_name), ['/first', '/second']);
  assert.equal(urls[1], '/api/sessions/paged/catalog?kind=commands&limit=200&next=more%2B%2F');
});

test('HTTP failures reject instead of becoming a permanently empty or partial command menu', async (t) => {
  let calls = 0;
  t.mock.method(globalThis, 'fetch', async () => ++calls % 2 === 1
    ? json({ code: 'session_unavailable', detail: 'try again' }, 503)
    : json({ loaded: { revision: 'r', commands: [command('/partial')], next: 'later' } }));
  await assert.rejects(catalogue('broken'), error => error.status === 503 && error.message === 'try again');
  await assert.rejects(catalogue('broken'), error => error.status === 503);
});

test('a changed revision cannot splice commands from two different loaded compositions', async (t) => {
  let calls = 0;
  t.mock.method(globalThis, 'fetch', async () => json(++calls === 1
    ? { loaded: { revision: 'old', commands: [command('/removed')], next: 'later' } }
    : page('new', [command('/replacement')])));
  await assert.rejects(catalogue('changing'), error => error.code === 'catalog_changed');
});

test('a closed chat can abort its catalog request', async (t) => {
  const controller = new AbortController();
  t.mock.method(globalThis, 'fetch', (_url, options) => new Promise((_resolve, reject) => {
    assert.equal(options.signal, controller.signal);
    options.signal.addEventListener('abort', () => reject(options.signal.reason), { once: true });
  }));
  const pending = catalogue('closing', controller.signal);
  controller.abort();
  await assert.rejects(pending, error => error.name === 'AbortError');
});
