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
const { addressChange, nameFits, relayChange, shownRelay, trimName } =
  await import(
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
// automatic choice, else the built-in one. Clearing the field resets it to
// the environment's, or, with none, measures the public relays again, which
// the form cannot predict. Each relay is one of a few, typed in any of its
// spellings.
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
      fc.option(relay),
      fc.boolean(),
      fc.option(fc.tuple(relay, fc.nat())),
      (saved, environment, chosen, enabled, typed) => {
        const source = saved
          ? 'saved'
          : environment
            ? 'environment'
            : chosen
              ? 'automatic'
              : 'unchosen';
        const current = saved ?? environment ?? chosen ?? builtin;
        const listing = { relay: current, relay_source: source, enabled };
        const shown = shownRelay(listing);
        // Only before the daemon chose anything, with pairing off, is the
        // field empty, so an untouched empty field changes nothing.
        assert.equal(shown === '', source === 'unchosen' && !enabled);
        const draft = typed
          ? spellings[typed[0]][typed[1] % spellings[typed[0]].length]
          : '';
        const sent = addressChange(
          { web_url: base.web_url, relay: shown },
          {
            relay: draft,
          },
        );
        const reset = environment ?? undefined;
        const expected = !('relay' in sent)
          ? 'none'
          : typed
            ? typed[0] === current
              ? 'none'
              : 'move'
            : reset === undefined
              ? 'measure'
              : reset === current
                ? 'none'
                : 'move';
        assert.equal(relayChange(current, shown, draft, reset), expected);
        assert.equal(relayChange(current, shown, undefined, reset), 'none');
      },
    ),
    500,
  );
});

// The daemon takes a paired app's name of at most 80 UTF-8 bytes once
// trimmed. A limit on characters lets a name of accented letters, CJK, or
// emoji through the form, and the daemon refuses it. The daemon trims with
// Erlang's rule, not `String.trim`: around a name, padding of what it trims
// never counts, and a no-break space it keeps always does.
test('a name fits exactly when the daemon would take its length', () => {
  const letter = fc.constantFrom('a', 'é', '漢', '😀', '\u00a0');
  const piece = fc.oneof(letter, fc.constant(' '));
  const pad = fc
    .array(
      fc.constantFrom(
        ' ',
        '\t',
        '\r\n',
        '\u0085',
        '\u200e',
        '\u200f',
        '\u2028',
      ),
      { maxLength: 4 },
    )
    .map((parts) => parts.join(''));
  check(
    fc.property(
      pad,
      letter,
      fc.array(piece, { maxLength: 90, size: 'max' }),
      letter,
      pad,
      (before, first, parts, last, after) => {
        const core = first + parts.join('') + last;
        const name = before + core + after;
        assert.equal(trimName(name), core);
        assert.equal(nameFits(name), Buffer.byteLength(core, 'utf8') <= 80);
      },
    ),
    500,
  );
});

// The daemon's own test reads the same cases, so the two rules cannot drift.
test('a name fits as the daemon trims and measures it', async () => {
  const fixture = JSON.parse(
    await readFile(
      new URL(
        '../../test/fixtures/pairing-browser-names.json',
        import.meta.url,
      ),
      'utf8',
    ),
  );
  for (const { about, name, trimmed, fits } of fixture.cases) {
    assert.equal(trimName(name), trimmed, about);
    assert.equal(nameFits(name), fits, about);
  }
});
