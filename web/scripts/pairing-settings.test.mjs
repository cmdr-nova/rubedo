// The pairing settings' requests, against the real store compiled with only
// its HTTP calls and the paired link stubbed. In a paired browser, turning
// pairing off or moving the relay ends the connection the page talks
// through, so no request may follow on that connection. And a read started
// before a change must not undo what the change showed.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const apiURL = moduleURL(`
  export class ApiError extends Error {
    constructor(status, code, message) {
      super(message); this.status = status; this.code = code;
    }
  }
  export const calls = [];
  export const replies = new Map();
  export function reset() { calls.length = 0; replies.clear(); }
  function answer(name, args) {
    calls.push([name, ...args]);
    const queue = replies.get(name) ?? [];
    const reply = queue.shift();
    if (typeof reply === 'function') return reply(...args);
    if (reply instanceof Error) return Promise.reject(reply);
    return Promise.resolve(reply);
  }
  export const pairingSettings = (...args) => answer('read', []);
  export const changePairingAddresses = (...args) => answer('configure', args);
  export const createPairingInvitation = (...args) => answer('invite', args);
  export const disablePairing = (...args) => answer('disable', args);
  export const changePairedBrowser = (...args) => answer('browser', args);
`);
const api = await import(apiURL);
const source = (file) =>
  readFile(new URL(`../src/lib/settings/${file}`, import.meta.url), 'utf8');
const addressesURL = moduleURL(
  stripTypeScriptTypes(await source('pairing-addresses.ts'), {
    mode: 'transform',
  }),
);
const invitationURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../src/lib/invitation.ts', import.meta.url),
      'utf8',
    ),
    { mode: 'transform' },
  ),
);
const compiled = compileModule(
  stripTypeScriptTypes(await source('pairing.svelte.ts'), {
    mode: 'transform',
  }),
  { filename: 'pairing.svelte.js', generate: 'client' },
).js.code.replace(/from (['"])(.*?)\1/g, (_, _quote, path) => {
  const local = new Map([
    ['../api', apiURL],
    ['./pairing-addresses', addressesURL],
    ['../invitation', invitationURL],
  ]);
  return `from ${JSON.stringify(local.get(path) ?? import.meta.resolve(path))}`;
});
const { PairingStore } = await import(moduleURL(compiled));

const oldRelay = 'https://old.example/';
const newRelay = 'https://new.example/';
const listing = (fields = {}) => ({
  enabled: true,
  browsers: [],
  web_url: 'https://app.albedo.sh',
  relay: oldRelay,
  etag: '"e1"',
  ...fields,
});
const invitation = (relay = oldRelay) => ({
  code: 'c'.repeat(43),
  expires_at: 1_800_000_000,
  endpoint_id: 'd'.repeat(64),
  relay,
  web_url: 'https://app.albedo.sh',
});
const transportLost = () =>
  Object.assign(new Error('The connection closed.'), {
    name: 'IrohTransportError',
  });

function deferred() {
  let resolve;
  const promise = new Promise((done) => (resolve = done));
  return { promise, resolve };
}

/** A paired link that records what the store asked of it. */
function pairedLink() {
  const back = deferred();
  const link = {
    moved: [],
    waiting: 0,
    async moveRelay(relay) {
      link.moved.push(relay);
      api.calls.push(['move', relay]);
    },
    reconnected() {
      link.waiting++;
      return { done: back.promise, cancel() {} };
    },
    reconnect: () => back.resolve(),
  };
  return link;
}

function reply(name, ...values) {
  api.replies.set(name, [...(api.replies.get(name) ?? []), ...values]);
}

async function started(link) {
  api.reset();
  const store = new PairingStore(link);
  reply('read', listing());
  await store.refresh();
  api.calls.length = 0;
  return store;
}

const names = () => api.calls.map((call) => call[0]);

test('the local page reads the listing after each change', async () => {
  const store = await started(undefined);
  reply('configure', { web_url: 'https://app.albedo.sh', relay: newRelay });
  reply('invite', invitation(newRelay));
  reply('read', listing({ relay: newRelay, etag: '"e2"' }));
  await store.create(
    '',
    { relay: newRelay },
    undefined,
    () => {},
    () => {},
  );
  assert.deepEqual(names(), ['configure', 'invite', 'read']);
  assert.equal(store.invitation.relay, newRelay);
  // The link opens the daemon's web address with the invitation's bytes:
  // version 2, then the endpoint ID.
  const [page, encoded] = store.invitation.link.split('#pair=');
  assert.equal(page, 'https://app.albedo.sh');
  const bytes = Buffer.from(encoded, 'base64url');
  assert.equal(bytes[0], 2);
  assert.equal(bytes.subarray(1, 33).toString('hex'), 'd'.repeat(64));

  api.calls.length = 0;
  reply('disable', undefined);
  reply('read', listing({ enabled: false, relay: newRelay }));
  await store.disable(() => {});
  assert.deepEqual(names(), ['disable', 'read']);
  assert.equal(store.phase, 'ready');
  assert.equal(store.listing.enabled, false);
});

test('a paired disable sends nothing after its answer', async () => {
  const store = await started(pairedLink());
  reply('disable', undefined);
  let done = 0;
  await store.disable(() => done++);
  assert.deepEqual(names(), ['disable']);
  assert.equal(done, 1);
  assert.equal(store.phase, 'paused');
  assert.equal(store.listing.enabled, false);
  assert.equal(store.error, '');
});

test('a paired disable whose answer is lost says the outcome is unknown', async () => {
  const store = await started(pairedLink());
  reply('disable', transportLost());
  await store.disable(() => {});
  assert.deepEqual(names(), ['disable']);
  assert.equal(store.phase, 'unknown');
  assert.equal(store.listing.enabled, true);
});

test('a paired disable the daemon refused stays on screen as an error', async () => {
  const store = await started(pairedLink());
  reply('disable', new api.ApiError(503, 'request_unavailable', 'busy'));
  reply('read', listing());
  await store.disable(() => {});
  assert.deepEqual(names(), ['disable', 'read']);
  assert.equal(store.phase, 'ready');
  assert.equal(store.error, 'busy');
});

test('an invitation that cannot be written is an error, not a link', async () => {
  for (const link of [undefined, pairedLink()]) {
    const store = await started(link);
    reply('invite', { ...invitation(), code: 'c'.repeat(42) });
    reply('read', listing());
    await store.create(
      '',
      {},
      undefined,
      () => {},
      () => {},
    );
    assert.deepEqual(names(), ['invite', 'read']);
    assert.equal(store.invitation, undefined);
    assert.equal(store.phase, 'ready');
    assert.notEqual(store.error, '');
  }
});

test('a paired relay move reconnects through the new relay before inviting', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('configure', { web_url: 'https://app.albedo.sh', relay: newRelay });
  reply('invite', invitation(newRelay));
  reply('read', listing({ relay: newRelay, etag: '"e2"' }));
  const creating = store.create(
    '',
    { relay: 'https://NEW.example' },
    undefined,
    () => {},
    () => {},
  );
  // Nothing goes out on the old connection after the change.
  await new Promise((done) => setTimeout(done, 20));
  assert.deepEqual(names(), ['configure', 'move']);
  // The saved pairing follows the relay the daemon reports, not the field.
  assert.deepEqual(link.moved, [newRelay]);
  assert.equal(store.phase, 'reconnecting');
  link.reconnect();
  await creating;
  assert.deepEqual(names(), ['configure', 'move', 'invite', 'read']);
  assert.equal(store.phase, 'ready');
  assert.equal(store.invitation.relay, newRelay);
});

test('a paired change of the web address alone needs no reconnect', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('configure', { web_url: 'https://web.example', relay: oldRelay });
  reply('invite', invitation());
  reply('read', listing({ web_url: 'https://web.example', etag: '"e2"' }));
  await store.create(
    '',
    { web_url: 'https://web.example' },
    undefined,
    () => {},
    () => {},
  );
  assert.deepEqual(names(), ['configure', 'invite', 'read']);
  assert.equal(link.waiting, 0);
});

test('a read started before an invitation cannot erase it', async () => {
  const store = await started(undefined);
  // A focus read starts and stalls on the old state.
  const slow = deferred();
  reply('read', () => slow.promise);
  const focus = store.refresh();
  // An invitation is created meanwhile, with its own read.
  reply('invite', invitation(newRelay));
  reply('read', listing({ relay: newRelay, etag: '"e2"' }));
  await store.create(
    '',
    {},
    undefined,
    () => {},
    () => {},
  );
  assert.equal(store.invitation.relay, newRelay);
  // The stale read finishes last, on the old relay and the old ETag.
  slow.resolve(listing());
  await focus;
  assert.equal(store.invitation?.relay, newRelay);
  assert.equal(store.listing.etag, '"e2"');
  assert.equal(store.listing.relay, newRelay);
});

test('a stale read that fails does not report over a newer one', async () => {
  const store = await started(undefined);
  const slow = deferred();
  reply('read', () => slow.promise);
  const focus = store.refresh();
  reply('read', listing({ etag: '"e2"' }));
  await store.refresh();
  slow.resolve(Promise.reject(new api.ApiError(403, 'forbidden', 'gone')));
  await focus;
  assert.equal(store.error, '');
  assert.equal(store.listing.etag, '"e2"');
});
