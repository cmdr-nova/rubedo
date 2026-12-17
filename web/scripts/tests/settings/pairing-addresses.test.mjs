// The pairing form changes only the addresses the user edited, and warns
// about the relay only when it would really move.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/settings/pairing-addresses.ts', import.meta.url),
    'utf8',
  ),
);
const {
  addressChange,
  nameFits,
  relayChange,
  settledEdits,
  shownRelay,
  trimName,
} = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const builtin = 'https://use1-1.relay.n0.iroh.link/';
const base = { web_url: 'https://app.albedo.sh', relay: builtin };

const { check, fc } = await import('../../property.mjs');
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
      (saved, environment, chosen, measures, typed) => {
        const source = saved
          ? 'saved'
          : environment
            ? 'environment'
            : chosen
              ? 'automatic'
              : 'unchosen';
        const current = saved ?? environment ?? chosen ?? builtin;
        const listing = {
          relay: current,
          relay_source: source,
          measures_relay: measures,
        };
        const shown = shownRelay(listing);
        // The field is empty exactly when the daemon says the next
        // invitation measures, and otherwise names the relay it uses, so an
        // untouched empty field changes nothing.
        assert.equal(shown, measures ? '' : current);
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

// After a reconnect, an edit the lost change never sent stays as typed, even
// when the listing changed elsewhere meanwhile. A sent one goes exactly when
// the listing shows it, in any spelling of the relay.
test('only a sent edit the listing shows is forgotten after a reconnect', () => {
  const webs = ['https://app.albedo.sh', 'https://web.example'];
  check(
    fc.property(
      fc.record({
        web_url: fc.constantFrom(...webs),
        relay: relay,
      }),
      fc.record(
        {
          web_url: fc.constantFrom('', ...webs),
          relay: fc.constantFrom('', ...relays),
        },
        { requiredKeys: [] },
      ),
      fc.option(
        fc.record(
          {
            web_url: fc.constantFrom(null, ...webs),
            relay: fc.tuple(relay, fc.nat()),
          },
          { requiredKeys: [] },
        ),
        { nil: undefined },
      ),
      (now, draft, picked) => {
        const sent = picked && {
          ...picked,
          ...(picked.relay && {
            relay:
              spellings[picked.relay[0]][
                picked.relay[1] % spellings[picked.relay[0]].length
              ],
          }),
        };
        const kept = settledEdits(now, draft, sent);
        const webDone =
          typeof sent?.web_url === 'string' && sent.web_url === now.web_url;
        const relayDone =
          picked?.relay !== undefined && picked.relay[0] === now.relay;
        assert.equal(kept.applied, webDone || relayDone);
        assert.equal('web_url' in kept.draft, 'web_url' in draft && !webDone);
        assert.equal('relay' in kept.draft, 'relay' in draft && !relayDone);
        for (const key of Object.keys(kept.draft))
          assert.equal(kept.draft[key], draft[key]);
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
        '../../../../test/fixtures/pairing-browser-names.json',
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
