// Unified search matcher (`format.ts`): verifies that web and TUI produce
// identical rankings and character highlights on `test/fixtures/search/cases.json`.
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/format.ts', import.meta.url), 'utf8'));
const { compareRank, matchFields, rank, searchWords } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const fixture = JSON.parse(await readFile(new URL('../../test/fixtures/search/cases.json', import.meta.url), 'utf8'));

for (const c of fixture.cases) {
  test(c.name, () => {
    const got = rank(c.items, c.query, (item) => item.fields).map((item) => item.id);
    assert.deepEqual(got, c.want);
    if (c.want_hits) {
      const words = searchWords(c.query);
      for (const [id, wantHits] of Object.entries(c.want_hits)) {
        const item = c.items.find((it) => it.id === id);
        const matched = matchFields(words, ...item.fields);
        assert.ok(matched, `expected ${id} to match ${c.query}`);
        assert.deepEqual(matched.hits, wantHits, `hits for ${id} on ${c.query}`);
      }
    }
  });
}
