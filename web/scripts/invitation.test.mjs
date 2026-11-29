// A pasted invitation is the whole link or only the part after the #.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(new URL('../src/lib/invitation.ts', import.meta.url), 'utf8'),
);
const { pastedInvitation } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

test('reads the invitation from a pasted link or fragment', () => {
  for (const [text, expected] of [
    ['https://app.albedo.sh#pair=abc-_1', 'abc-_1'],
    ['  https://example.org/albedo/?x=1#pair=abc\n', 'abc'],
    ['#pair=abc', 'abc'],
    ['pair=abc', 'abc'],
    ['https://app.albedo.sh/?pair=abc', null],
    ['https://app.albedo.sh', null],
    ['https://app.albedo.sh#pair=', null],
    ['abc', null],
    ['', null],
  ]) {
    assert.equal(pastedInvitation(text), expected, text);
  }
});

const { check, fc } = await import('./property.mjs');
const { computerID } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);
const code = fc.stringMatching(/^[A-Za-z0-9_-]{1,80}$/);

test('any link carrying a pair fragment yields exactly its code', () => {
  check(
    fc.property(
      fc.webUrl({ withQueryParameters: true }),
      code,
      fc.constantFrom('', ' ', '\n', '\t '),
      (page, invitation, space) => {
        const link = `${space}${page}#pair=${invitation}${space}`;
        assert.equal(pastedInvitation(link), invitation);
        assert.equal(pastedInvitation(`#pair=${invitation}`), invitation);
        // The page's own query never counts as an invitation.
        assert.equal(pastedInvitation(`${page}?pair=${invitation}`), null);
      },
    ),
    300,
  );
});

test('short pasted text never throws and never yields an empty code', () => {
  check(
    fc.property(fc.string({ unit: 'grapheme', maxLength: 200 }), (text) => {
      const found = pastedInvitation(text);
      assert.ok(found === null || found.length > 0);
    }),
    500,
  );
});

test('a computer ID shows its first twelve characters in groups of four', () => {
  check(
    fc.property(fc.stringMatching(/^[0-9a-f]{0,64}$/), (id) => {
      const first = id.slice(0, 12);
      const groups = [first.slice(0, 4), first.slice(4, 8), first.slice(8)];
      assert.equal(
        computerID(id),
        groups.filter((group) => group !== '').join(' '),
      );
    }),
    300,
  );
});

const { invitationBytes, linkLength, takeInvitation } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);
// Invitations around the bindings' limit, and filler that makes the link
// around its own limit.
const sized = fc
  .integer({ min: 1, max: 3 })
  .chain((step) =>
    fc.constantFrom(
      1,
      invitationBytes - 1,
      invitationBytes,
      invitationBytes + 1,
      invitationBytes + step * 1000,
    ),
  );
const filler = fc.oneof(
  fc.integer({ min: 0, max: 100 }),
  fc.integer({ min: linkLength - invitationBytes - 100, max: linkLength }),
  fc.constant(1_000_000),
);

test('a pasted invitation past either limit is never read', () => {
  check(
    fc.property(sized, filler, (size, padding) => {
      const invitation = 'a'.repeat(size);
      const link = `https://app.albedo.sh/${'p'.repeat(padding)}#pair=${invitation}`;
      const expected =
        link.length > linkLength + 64 || size > invitationBytes
          ? ''
          : invitation;
      assert.equal(pastedInvitation(link), expected);
    }),
    200,
  );
});

test('the address loses an invitation of any size', () => {
  check(
    fc.property(sized, filler, (size, padding) => {
      const invitation = 'a'.repeat(size);
      const hash = `#pair=${invitation}&x=${'p'.repeat(padding)}`;
      const replaced = [];
      globalThis.location = { pathname: '/', search: '?q', hash };
      globalThis.history = {
        state: null,
        replaceState(_state, _title, url) {
          replaced.push(url);
          location.hash = '';
        },
      };
      const expected =
        hash.length > linkLength || size > invitationBytes ? '' : invitation;
      assert.equal(takeInvitation(), expected);
      assert.deepEqual(replaced, ['/?q']);
      assert.equal(location.hash, '');
    }),
    200,
  );
});
