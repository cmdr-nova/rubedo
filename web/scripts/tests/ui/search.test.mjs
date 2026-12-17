// Palette ranking runs in the browser; daemon E2E cannot exercise typo tolerance or protect strict filters.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/ui/format.ts', import.meta.url),
    'utf8',
  ),
);
const { rank, matchFields, searchWords } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);
const search = (query, entries) => rank(entries, query, (entry) => entry, true);

test('clean matches precede typo matches, even with several query words', () => {
  assert.deepEqual(search('tiles', ['layout: titles', 'layout: tiles']), [
    'layout: tiles',
    'layout: titles',
  ]);
  assert.deepEqual(
    search('layout tiles', ['layout: titles', 'layout: tiles']),
    ['layout: tiles', 'layout: titles'],
  );
  assert.deepEqual(search('zoom', ['room', 'zoomed', 'zoom']), [
    'zoom',
    'zoomed',
    'room',
  ]);
});

test('typos do not broaden short queries, punctuation, or unrelated words', () => {
  assert.deepEqual(search('cat', ['bat']), []);
  assert.deepEqual(search('c++', ['c']), []);
  assert.deepEqual(search('qqqqqq', ['layout: tiles', 'settings: open']), []);
  assert.deepEqual(search('layout qqqq', ['layout: tiles']), []);
  assert.deepEqual(search('x'.repeat(65), ['x'.repeat(64) + 'y']), []);
});

test('other filters keep strict matching unless explicitly opted in', () => {
  assert.deepEqual(
    rank(['layout: tiles'], 'tiels', (entry) => entry),
    [],
  );
  assert.equal(matchFields(searchWords('tiels'), 'layout: tiles'), null);
});

test('typos count unicode scalars and can match across fields', () => {
  assert.deepEqual(search('cfaé', ['café']), ['café']);
  assert.deepEqual(
    rank(
      [['session: notes', 'albedo']],
      'ntoes albeod',
      (entry) => entry,
      true,
    ),
    [['session: notes', 'albedo']],
  );
});

// A palette word written with up to its allowance of typos (one below six
// letters, two from six) must still find the entry, whatever the edits:
// substitution, insertion, deletion, or swapping neighbours, anywhere in the
// word, and with more of the entry's word after it. Typo matches only add to
// the strict matches, after them and in their order, and never for a query
// shorter than four letters.
const letter = fc.constantFrom(...'abcdeilnorst');
const edit = fc.record({
  kind: fc.constantFrom('substitute', 'insert', 'delete', 'swap'),
  at: fc.nat(),
  letter,
});
function applyEdits(word, edits) {
  const chars = Array.from(word);
  for (const { kind, at, letter: ch } of edits) {
    const i = at % (chars.length + (kind === 'insert' ? 1 : 0));
    if (kind === 'substitute') chars[i] = ch;
    else if (kind === 'insert') chars.splice(i, 0, ch);
    else if (kind === 'delete' && chars.length > 1) chars.splice(i, 1);
    else if (kind === 'swap' && i + 1 < chars.length)
      [chars[i], chars[i + 1]] = [chars[i + 1], chars[i]];
  }
  return chars.join('');
}

test('a word within its typo allowance always finds the entry', () => {
  check(
    fc.property(
      fc.array(letter, { minLength: 4, maxLength: 9 }).map((cs) => cs.join('')),
      fc.array(edit, { maxLength: 2 }),
      fc.array(letter, { maxLength: 3 }).map((cs) => cs.join('')),
      (word, edits, tail) => {
        const allowance = word.length >= 6 ? 2 : 1;
        fc.pre(edits.length <= allowance);
        // The matcher counts a swap as one edit only when no other edit
        // touches the swapped pair (optimal string alignment), so a swap
        // beside a second edit may cost three.
        fc.pre(edits.length < 2 || edits.every((e) => e.kind !== 'swap'));
        const entry = `open: ${applyEdits(word, edits)}${tail}`;
        assert.deepEqual(search(word, [entry]), [entry], `${word} -> ${entry}`);
      },
    ),
    300,
  );
});

test('typo matches only follow the strict ones, and never for short queries', () => {
  const words = fc
    .array(letter, { minLength: 1, maxLength: 7 })
    .map((cs) => cs.join(''));
  check(
    fc.property(
      fc.array(
        fc
          .array(words, { minLength: 1, maxLength: 3 })
          .map((ws) => ws.join(' ')),
        { maxLength: 6 },
      ),
      fc.array(words, { minLength: 1, maxLength: 2 }).map((ws) => ws.join(' ')),
      (entries, query) => {
        const strict = rank(entries, query, (entry) => entry);
        const tolerant = search(query, entries);
        assert.deepEqual(tolerant.slice(0, strict.length), strict, query);
        if (searchWords(query).every((word) => Array.from(word).length < 4)) {
          assert.deepEqual(tolerant, strict, query);
        }
      },
    ),
    300,
  );
  // A short word one edit from the entry's word stays strict.
  check(
    fc.property(
      fc.array(letter, { minLength: 2, maxLength: 3 }).map((cs) => cs.join('')),
      edit,
      (word, change) => {
        const entry = `open: ${applyEdits(word, [change])}`;
        assert.deepEqual(
          search(word, [entry]),
          rank([entry], word, (x) => x),
          `${word} -> ${entry}`,
        );
      },
    ),
    300,
  );
});
