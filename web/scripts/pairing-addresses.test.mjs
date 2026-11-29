// The pairing form changes only the addresses the user edited, and warns
// about the relay only when it would really move.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../src/lib/settings/pairing-addresses.ts', import.meta.url),
    'utf8',
  ),
);
const { addressChange, builtinRelay, relayWouldChange } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const base = { web_url: 'https://app.albedo.sh', relay: builtinRelay };

test('only edited fields are sent, and an emptied field restores its default', () => {
  for (const [draft, expected] of [
    [{}, {}],
    [{ web_url: base.web_url, relay: base.relay }, {}],
    [{ web_url: ' https://example.org ' }, { web_url: 'https://example.org' }],
    [
      { relay: 'https://relay.example.org' },
      { relay: 'https://relay.example.org' },
    ],
    [{ web_url: '' }, { web_url: null }],
    [
      { web_url: '   ', relay: '' },
      { web_url: null, relay: null },
    ],
  ]) {
    assert.deepEqual(
      addressChange(base, draft),
      expected,
      JSON.stringify(draft),
    );
  }
});

test('the relay warning follows a real change of relay', () => {
  const custom = 'https://relay.example.org/';
  for (const [current, draft, expected] of [
    [builtinRelay, undefined, false],
    [builtinRelay, builtinRelay, false],
    [builtinRelay, builtinRelay.slice(0, -1), false],
    [builtinRelay, '', false],
    [builtinRelay, custom, true],
    [custom, 'https://relay.example.org', false],
    [custom, '', true],
    [custom, ' ', true],
  ]) {
    assert.equal(
      relayWouldChange(current, draft),
      expected,
      `${current} <- ${draft}`,
    );
  }
});

const { check, fc } = await import('./property.mjs');
const address = fc.oneof(
  fc.constantFrom('', ' ', base.web_url, base.relay),
  fc.webUrl(),
  fc.string({ maxLength: 40 }),
);
const draft = fc.record(
  { web_url: address, relay: address },
  { requiredKeys: [] },
);

test('a change names only edited fields and applying it twice changes nothing more', () => {
  check(
    fc.property(draft, (edits) => {
      const change = addressChange(base, edits);
      for (const key of Object.keys(change)) {
        assert.ok(key in edits, `${key} was not edited`);
        const typed = edits[key].trim();
        assert.notEqual(typed, base[key]);
        assert.equal(change[key], typed === '' ? null : typed);
      }
      for (const key of ['web_url', 'relay'])
        if (!(key in change) && key in edits)
          assert.equal(edits[key].trim(), base[key]);
      // Starting from what the change produced, the same edits are a no-op
      // for every field that now holds the typed value.
      const after = { ...base };
      for (const [key, value] of Object.entries(change))
        if (value !== null) after[key] = value;
      for (const [key, value] of Object.entries(addressChange(after, edits)))
        assert.equal(value, null, `${key} changed twice`);
    }),
    500,
  );
});

test('the relay warning never fires for the relay already in use', () => {
  check(
    // A saved relay is an origin ending in one slash.
    fc.property(fc.domain(), (host) => {
      const current = `https://${host}/`;
      assert.equal(relayWouldChange(current, current), false);
      assert.equal(relayWouldChange(current, current.slice(0, -1)), false);
      assert.equal(relayWouldChange(current, ` ${current} `), false);
      assert.equal(relayWouldChange(current, current + 'x'), true);
    }),
    300,
  );
});
