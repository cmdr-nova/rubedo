// Palette ranking runs in the browser; daemon E2E cannot exercise typo tolerance or protect strict filters.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(new URL('../src/lib/format.ts', import.meta.url), 'utf8'),
);
const { rank, matchFields, searchWords } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);
const search = (query, entries) => rank(entries, query, (entry) => entry, true);

test('palette accepts transposition, substitution, insertion and deletion in words and categories', () => {
  for (const query of [
    'layuot tiles',
    'layout tiels',
    'layout tilrs',
    'layout tilles',
    'layout tils',
  ]) {
    assert.deepEqual(
      search(query, ['layout: tiles', 'layout: canvas']),
      ['layout: tiles'],
      query,
    );
  }
  assert.deepEqual(search('settnigs', ['settings: open']), ['settings: open']);
  assert.deepEqual(search('settign', ['settings: open']), ['settings: open']);
  assert.deepEqual(search('settix', ['settings: open']), ['settings: open']);
  assert.deepEqual(search('sessoin serach', ['session: search work']), [
    'session: search work',
  ]);
});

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
