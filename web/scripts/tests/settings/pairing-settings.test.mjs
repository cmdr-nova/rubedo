// The pairing settings' requests and screen states, against the real store
// compiled with only its HTTP calls and the paired link stubbed. In a paired
// browser, turning pairing off ends the connection the page talks through,
// so no request may follow on that connection, and a relay move is saved
// only after the browser proved the new relay. A read started before a
// change must not undo what the change showed.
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
  export const preparePairingMove = (...args) => answer('prepare', args);
  export const disablePairing = (...args) => answer('disable', args);
  export const changePairedBrowser = (...args) => answer('browser', args);
`);
const api = await import(apiURL);
const source = (file) =>
  readFile(
    new URL(`../../../src/lib/settings/${file}`, import.meta.url),
    'utf8',
  );
const addressesURL = moduleURL(
  stripTypeScriptTypes(await source('pairing-addresses.ts'), {
    mode: 'transform',
  }),
);
const invitationURL = moduleURL(
  stripTypeScriptTypes(
    await readFile(
      new URL('../../../src/lib/pairing/invitation.ts', import.meta.url),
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
    ['../pairing/invitation', invitationURL],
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
  relay_source: 'saved',
  measures_relay: false,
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

/**
 * A paired link that records what the store asked of it. `proving` and
 * `settling` hold the answers to `prove` and `settle` until a test gives
 * them.
 */
function pairedLink() {
  const link = {
    staged: [],
    dropped: [],
    closed: 0,
    proving: deferred(),
    settling: deferred(),
    signal: undefined,
    async stage(move) {
      link.staged.push(move);
      api.calls.push(['stage', move.relay]);
    },
    async drop(move) {
      link.dropped.push(move);
      api.calls.push(['drop', move.relay]);
    },
    prove(relay, until, signal) {
      api.calls.push(['prove', relay]);
      link.signal = signal;
      return link.proving.promise.then((outcome) => {
        if (outcome instanceof Error) throw outcome;
        return { close: () => link.closed++ };
      });
    },
    settle(proof, move) {
      api.calls.push(['settle', move.move]);
      return link.settling.promise;
    },
  };
  return link;
}

const prepared = (relay = newRelay) => ({
  move: 'm'.repeat(43),
  relay,
  expires_in: 60,
});

/** Waits until the store has made `count` calls. */
async function calls(count) {
  for (let turn = 0; turn < 1000 && api.calls.length < count; turn++)
    await new Promise((done) => setImmediate(done));
  assert.ok(api.calls.length >= count, `${names()}`);
}

/** Callbacks for `create` that count their runs. */
function callbacks() {
  const runs = { saved: 0, invited: 0, stale: 0 };
  return {
    runs,
    onSaved: () => runs.saved++,
    onInvited: () => runs.invited++,
    onStale: () => runs.stale++,
  };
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
  reply('configure', {
    web_url: 'https://app.albedo.sh',
    relay: newRelay,
    etag: '"e2"',
  });
  reply('invite', invitation(newRelay));
  reply('read', listing({ relay: newRelay, etag: '"e2"' }));
  await store.create('', { relay: newRelay }, undefined, callbacks());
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
    await store.create('', {}, undefined, callbacks());
    assert.deepEqual(names(), ['invite', 'read']);
    assert.equal(store.invitation, undefined);
    assert.equal(store.phase, 'ready');
    assert.notEqual(store.error, '');
  }
});

test('a paired relay move is saved only after the browser proves the new relay', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', prepared());
  reply('invite', invitation(newRelay));
  reply('read', listing({ relay: newRelay, etag: '"e2"' }));
  const done = callbacks();
  const creating = store.create(
    'tablet',
    { relay: 'https://NEW.example' },
    undefined,
    done,
  );
  // The computer reaches the new relay first; the browser then proves it,
  // keeping the move beside its saved relay.
  await calls(3);
  assert.deepEqual(names(), ['prepare', 'stage', 'prove']);
  assert.equal(api.calls[0][1], '"e1"');
  assert.deepEqual(link.staged, [{ relay: newRelay, move: 'm'.repeat(43) }]);
  assert.equal(store.phase, 'moving');
  assert.deepEqual(store.move, { step: 'connecting', relay: newRelay });
  assert.equal(done.runs.saved, 0);
  link.proving.resolve();
  await calls(4);
  assert.deepEqual(store.move, { step: 'confirming', relay: newRelay });
  link.settling.resolve('moved');
  await creating;
  assert.deepEqual(names(), [
    'prepare',
    'stage',
    'prove',
    'settle',
    'invite',
    'read',
  ]);
  assert.equal(store.phase, 'ready');
  assert.deepEqual(store.move, { step: 'moved', relay: newRelay });
  assert.equal(store.invitation.relay, newRelay);
  assert.deepEqual(done.runs, { saved: 1, invited: 1, stale: 0 });
});

test('a move the computer cannot bring online keeps every field', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', new api.ApiError(503, 'iroh_relay_unreachable', 'no relay'));
  reply('read', listing());
  const done = callbacks();
  await store.create('tablet', { relay: newRelay }, undefined, done);
  assert.deepEqual(names(), ['prepare', 'read']);
  assert.equal(store.phase, 'ready');
  assert.deepEqual(store.move, {
    step: 'unchanged',
    relay: newRelay,
    why: 'computer',
  });
  assert.equal(store.error, '');
  assert.deepEqual(done.runs, { saved: 0, invited: 0, stale: 0 });
});

test('a new relay this browser cannot reach leaves the old one in use', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', prepared());
  reply('read', listing());
  const done = callbacks();
  const creating = store.create('tablet', { relay: newRelay }, undefined, done);
  await calls(3);
  link.proving.resolve(transportLost());
  await creating;
  assert.deepEqual(names(), ['prepare', 'stage', 'prove', 'drop', 'read']);
  assert.deepEqual(store.move, {
    step: 'unchanged',
    relay: newRelay,
    why: 'browser',
  });
  assert.equal(store.phase, 'ready');
  assert.deepEqual(done.runs, { saved: 0, invited: 0, stale: 0 });
});

test('a move the computer no longer holds is reported as not made', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', prepared());
  reply('read', listing());
  const creating = store.create(
    '',
    { relay: newRelay },
    undefined,
    callbacks(),
  );
  await calls(3);
  link.proving.resolve();
  link.settling.resolve('unchanged');
  await creating;
  assert.deepEqual(names(), ['prepare', 'stage', 'prove', 'settle', 'read']);
  assert.deepEqual(store.move, {
    step: 'unchanged',
    relay: newRelay,
    why: 'expired',
  });
});

test('a lost answer to the prepare changes nothing', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', transportLost());
  await store.create('', { relay: newRelay }, undefined, callbacks());
  assert.deepEqual(names(), ['prepare']);
  assert.equal(store.phase, 'ready');
  assert.deepEqual(store.move, {
    step: 'unchanged',
    relay: newRelay,
    why: 'lost',
  });
  assert.deepEqual(link.staged, []);
});

test('a confirmation without an answer is unknown until a reconnect', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', prepared());
  const creating = store.create(
    '',
    { relay: newRelay },
    undefined,
    callbacks(),
  );
  await calls(3);
  link.proving.resolve();
  link.settling.resolve('unknown');
  await creating;
  assert.deepEqual(names(), ['prepare', 'stage', 'prove', 'settle']);
  assert.equal(store.phase, 'unknown');
  assert.equal(store.move.relay, newRelay);
  // The move stays staged for the transport to settle.
  assert.deepEqual(link.dropped, []);
  reply('read', listing({ relay: newRelay }));
  store.reconnect();
  await calls(5);
  assert.equal(store.phase, 'ready');
  assert.equal(store.move, undefined);
});

test('closing the screen ends the wait without asking for an invitation', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', prepared());
  const creating = store.create(
    '',
    { relay: newRelay },
    undefined,
    callbacks(),
  );
  await calls(3);
  store.dispose();
  assert.equal(link.signal.aborted, true);
  link.proving.resolve(new DOMException('closed', 'AbortError'));
  await creating;
  assert.deepEqual(names(), ['prepare', 'stage', 'prove', 'drop']);
  assert.equal(store.move, undefined);
});

test('a move confirmed after the screen closed is still saved', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', prepared());
  const creating = store.create(
    '',
    { relay: newRelay },
    undefined,
    callbacks(),
  );
  await calls(3);
  link.proving.resolve();
  await calls(4);
  store.dispose();
  link.settling.resolve('moved');
  await creating;
  // The link saved the move in `settle`; the closed screen asks for nothing.
  assert.deepEqual(names(), ['prepare', 'stage', 'prove', 'settle']);
  assert.deepEqual(link.dropped, []);
});

test('fields stay as typed when the invitation fails', async () => {
  const store = await started(undefined);
  reply('invite', new api.ApiError(503, 'request_unavailable', 'busy'));
  reply('read', listing());
  const done = callbacks();
  await store.create('tablet', {}, undefined, done);
  assert.deepEqual(done.runs, { saved: 1, invited: 0, stale: 0 });
  assert.equal(store.error, 'busy');
});

test('a replaced invitation goes even when the new one cannot be shown', async () => {
  const store = await started(undefined);
  reply('invite', invitation());
  reply('read', listing());
  await store.create('', {}, undefined, callbacks());
  assert.ok(store.invitation);
  reply('invite', { ...invitation(), code: 'c'.repeat(42) });
  reply('read', listing());
  await store.create('', {}, undefined, callbacks());
  assert.equal(store.invitation, undefined);
  assert.notEqual(store.error, '');
});

test('a paired change of the web address alone moves nothing', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('configure', {
    web_url: 'https://web.example',
    relay: oldRelay,
    etag: '"e2"',
  });
  reply('invite', invitation());
  reply('read', listing({ web_url: 'https://web.example', etag: '"e2"' }));
  await store.create(
    '',
    { web_url: 'https://web.example' },
    undefined,
    callbacks(),
  );
  assert.deepEqual(names(), ['configure', 'invite', 'read']);
  assert.equal(store.move, undefined);
});

test('a paired change of both addresses saves the web address first', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('configure', {
    web_url: 'https://web.example',
    relay: oldRelay,
    etag: '"e2"',
  });
  reply('prepare', prepared());
  const creating = store.create(
    '',
    { web_url: 'https://web.example', relay: newRelay },
    undefined,
    callbacks(),
  );
  await calls(4);
  assert.deepEqual(names(), ['configure', 'prepare', 'stage', 'prove']);
  // The web address alone, and the move from the validator it returned.
  assert.deepEqual(api.calls[0][2], { web_url: 'https://web.example' });
  assert.equal(api.calls[1][1], '"e2"');
  link.proving.resolve(transportLost());
  reply('read', listing());
  await creating;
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
  await store.create('', {}, undefined, callbacks());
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

test('a reset from a paired browser with no fixed target names no relay until the computer measures', async () => {
  const link = pairedLink();
  const store = await started(link);
  reply('prepare', new api.ApiError(503, 'iroh_relay_unreachable', 'no relay'));
  reply('read', listing());
  await store.create('tablet', { relay: '' }, undefined, callbacks());
  // The reset goes to the computer as a staged move, never as a plain change.
  assert.deepEqual(names(), ['prepare', 'read']);
  assert.equal(api.calls[0][2], null);
  assert.deepEqual(store.move, {
    step: 'unchanged',
    relay: '',
    why: 'computer',
  });
});

test('an empty relay field before the first pairing changes nothing', async () => {
  const store = await started(undefined);
  api.reset();
  reply(
    'read',
    listing({ enabled: false, relay_source: 'unchosen', measures_relay: true }),
  );
  await store.refresh();
  api.calls.length = 0;
  reply('invite', invitation());
  reply('read', listing());
  await store.create('', { relay: '' }, undefined, callbacks());
  assert.deepEqual(names(), ['invite', 'read']);
});

test('a reconnect reports only what the lost change had sent', async () => {
  const link = pairedLink();
  // The web address went out and its answer was lost; the relay never did.
  let store = await started(link);
  reply('configure', transportLost());
  await store.create(
    '',
    { web_url: 'https://web.example', relay: '' },
    undefined,
    callbacks(),
  );
  assert.equal(store.phase, 'unknown');
  reply('read', listing({ etag: '"e2"' }));
  assert.deepEqual(await store.reconnect(), {
    web_url: 'https://web.example',
  });
  // A reset whose confirmation was lost names the relay the computer
  // measured, so the listing can show whether it took effect.
  store = await started(link);
  link.settling = deferred();
  reply('prepare', prepared(newRelay));
  const creating = store.create('', { relay: '' }, undefined, callbacks());
  await calls(3);
  link.proving.resolve();
  link.settling.resolve('unknown');
  await creating;
  reply('read', listing({ relay: newRelay, relay_source: 'automatic' }));
  assert.deepEqual(await store.reconnect(), { relay: newRelay });
  // After a change that succeeded, a change that loses its answer without
  // sending an address reports nothing, and neither does a reconnect with
  // nothing in doubt.
  reply('configure', {
    web_url: 'https://web.example',
    relay: newRelay,
    etag: '"e3"',
  });
  reply('invite', invitation(newRelay));
  reply('read', listing({ web_url: 'https://web.example', relay: newRelay }));
  await store.create(
    '',
    { web_url: 'https://web.example' },
    undefined,
    callbacks(),
  );
  assert.ok(store.invitation);
  reply('disable', transportLost());
  await store.disable(() => {});
  assert.equal(store.phase, 'unknown');
  reply('read', listing());
  assert.equal(await store.reconnect(), undefined);
  assert.equal(await store.reconnect(), undefined);
});

// Pairing is off with nothing chosen, but an app is paired, so the daemon
// keeps the built-in relay rather than measuring. The field shows that relay,
// and clearing it is a reset the daemon must hear.
test('a paused pairing that will not measure shows and resets its relay', async () => {
  const store = await started(undefined);
  api.reset();
  reply(
    'read',
    listing({
      enabled: false,
      relay_source: 'unchosen',
      measures_relay: false,
    }),
  );
  await store.refresh();
  api.calls.length = 0;
  reply('configure', {
    web_url: 'https://app.albedo.sh',
    relay: newRelay,
    relay_source: 'automatic',
    etag: '"e2"',
  });
  reply('invite', invitation(newRelay));
  reply('read', listing({ relay: newRelay, relay_source: 'automatic' }));
  await store.create('', { relay: '' }, undefined, callbacks());
  assert.deepEqual(names(), ['configure', 'invite', 'read']);
  assert.deepEqual(api.calls[0][2], { relay: null });
});
