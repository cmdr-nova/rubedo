// A paired page warns when its API version and the daemon's differ, and
// explains a refused sign-in protocol. A wrong decision either hides a real
// difference or nags about one the user dismissed.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const versions = await import(
  `data:text/javascript;base64,${Buffer.from(
    stripTypeScriptTypes(
      await readFile(
        new URL('../../../src/lib/pairing/versions.ts', import.meta.url),
        'utf8',
      ),
    ),
  ).toString('base64')}`
);

// Builds and daemons drawn from a small pool so runs revisit the same pairs.
const digests = ['a'.repeat(64), 'b'.repeat(64), 'c'.repeat(64)];
const operation = fc.oneof(
  fc.record({
    kind: fc.constant('connect'),
    // null is a daemon that predates `api_digest`.
    daemon: fc.constantFrom(...digests, null),
  }),
  fc.record({ kind: fc.constantFrom('lose', 'refused', 'dismiss') }),
  fc.record({
    kind: fc.constant('rebuild'),
    page: fc.constantFrom(...digests),
  }),
);

/**
 * Plays `operations` against the page's wiring: the link state, the digest
 * read on a connection, and the dismissal saved in browser storage. Each step
 * compares the decision with a model that keeps the last dismissed pair as
 * the two versions, not as a stored key. Returns what each step showed.
 */
function play(operations) {
  const seen = [];
  const stored = new Map();
  globalThis.localStorage = {
    getItem: (key) => stored.get(key) ?? null,
    setItem: (key, value) => stored.set(key, String(value)),
  };
  let page = digests[0];
  let link = 'connecting';
  let daemon;
  let dismissed;
  const shown = () =>
    versions.versionNotice(link, page, daemon, versions.readDismissed());
  for (const op of operations) {
    if (op.kind === 'connect') {
      link = 'connected';
      daemon = op.daemon;
    } else if (op.kind === 'lose') {
      link = 'offline';
      daemon = undefined;
    } else if (op.kind === 'refused') {
      link = 'other-version';
      daemon = undefined;
    } else if (op.kind === 'rebuild') {
      // A reload onto another page build starts over, keeping storage.
      page = op.page;
      link = 'connecting';
      daemon = undefined;
    } else if (shown() === 'api') {
      versions.saveDismissed(versions.pairKey(page, daemon));
      dismissed = { page, daemon };
    }
    const differs =
      link === 'connected' && daemon !== undefined && daemon !== page;
    const covered = dismissed?.page === page && dismissed?.daemon === daemon;
    const expected =
      link === 'other-version'
        ? 'protocol'
        : differs && !covered
          ? 'api'
          : 'none';
    assert.equal(shown(), expected, JSON.stringify(op));
    seen.push(expected);
  }
  return seen;
}

test('the version notice follows the versions and the last dismissal', () => {
  check(
    fc.property(fc.array(operation, { maxLength: 30 }), (operations) => {
      play(operations);
    }),
  );
});

test('named version sequences', () => {
  const [a, b] = digests;
  // Same versions show nothing.
  assert.deepEqual(play([{ kind: 'connect', daemon: a }]), ['none']);
  // Different versions show the notice until dismissed, and the dismissal
  // lasts across reconnects to the same daemon.
  assert.deepEqual(
    play([
      { kind: 'connect', daemon: b },
      { kind: 'dismiss' },
      { kind: 'lose' },
      { kind: 'connect', daemon: b },
    ]),
    ['api', 'none', 'none', 'none'],
  );
  // A new daemon or a new page build after a dismissal shows it again.
  assert.deepEqual(
    play([
      { kind: 'connect', daemon: b },
      { kind: 'dismiss' },
      { kind: 'connect', daemon: null },
      { kind: 'rebuild', page: b },
      { kind: 'connect', daemon: a },
    ]),
    ['api', 'none', 'api', 'none', 'api'],
  );
  // A refused protocol explains itself until a connection succeeds.
  assert.deepEqual(
    play([{ kind: 'refused' }, { kind: 'connect', daemon: a }]),
    ['protocol', 'none'],
  );
});
