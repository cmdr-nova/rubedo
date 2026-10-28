// Shared fixtures catch client ranking/highlight drift that daemon e2e cannot see.
// Their hit positions are Unicode scalars; the browser renders UTF-16 offsets.
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/format.ts', import.meta.url), 'utf8'));
const { matchFields, rank, searchWords, splitSegments } = await import(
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
        const chars = [...item.fields[0]];
        const offsets = [...item.fields[0].matchAll(/./gsu)].map((match) => match.index);
        assert.deepEqual(matched.hits, wantHits.map((i) => offsets[i]), `hits for ${id} on ${c.query}`);
        const highlighted = splitSegments(item.fields[0], matched.hits).filter((seg) => seg.hit).map((seg) => seg.text).join('');
        assert.equal(highlighted, wantHits.map((i) => chars[i]).join(''), `highlighted text for ${id}`);
      }
    }
  });
}
