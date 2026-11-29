// A pasted invitation is the whole link or only the part after the #.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../src/lib/hosted-invitation.ts', import.meta.url),
    'utf8',
  ),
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

test('arbitrary pasted text never throws and never yields an empty code', () => {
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
