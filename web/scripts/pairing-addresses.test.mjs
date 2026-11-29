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
const { addressChange, nameFits, relayWouldChange } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const builtin = 'https://use1-1.relay.n0.iroh.link/';
const base = { web_url: 'https://app.albedo.sh', relay: builtin };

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

// The daemon's relay is the saved one, else the environment's, else the
// built-in one; clearing the field resets it to the environment's or the
// built-in one. Each relay is one of a few, typed in any of its spellings.
const relays = [
  builtin,
  'https://relay.example.org/',
  'https://env.example/',
  'https://127.0.0.1/',
];
const spellings = {
  [builtin]: [builtin, builtin.slice(0, -1), ` ${builtin} `],
  'https://relay.example.org/': [
    'https://relay.example.org',
    'https://Relay.Example.org:443/',
  ],
  'https://env.example/': ['https://env.example/', 'HTTPS://ENV.example'],
  'https://127.0.0.1/': ['https://127.0.0.1./', 'https://127.0.0.1:443'],
};
const relay = fc.constantFrom(...relays);

test('the relay warning fires exactly when saving would move the relay', () => {
  check(
    fc.property(
      fc.option(relay),
      fc.option(relay),
      fc.option(fc.tuple(relay, fc.nat())),
      (saved, environment, typed) => {
        const reset = environment ?? builtin;
        const current = saved ?? reset;
        const destination = typed ? typed[0] : reset;
        const draft = typed
          ? spellings[typed[0]][typed[1] % spellings[typed[0]].length]
          : '';
        assert.equal(
          relayWouldChange(current, draft, reset),
          destination !== current,
        );
        assert.equal(relayWouldChange(current, undefined, reset), false);
      },
    ),
    500,
  );
});

// The daemon takes a paired app's name of at most 80 UTF-8 bytes once
// trimmed. A limit on characters lets a name of accented letters, CJK, or
// emoji through the form, and the daemon refuses it.
test('a name fits exactly when the daemon would take its length', () => {
  const piece = fc.constantFrom('a', 'é', '漢', '😀', ' ');
  const pad = fc.constantFrom('', ' ', '\u00a0', '\t ');
  check(
    fc.property(
      pad,
      fc.array(piece, { maxLength: 90, size: 'max' }),
      pad,
      (before, parts, after) => {
        const name = before + parts.join('') + after;
        assert.equal(
          nameFits(name),
          Buffer.byteLength(name.trim(), 'utf8') <= 80,
        );
      },
    ),
    500,
  );
});
