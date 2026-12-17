import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = await readFile(
  new URL('../../../src/lib/settings/configuration.ts', import.meta.url),
  'utf8',
);
const code = stripTypeScriptTypes(source, { mode: 'transform' });
const moduleURL = `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const { effectiveBoolean } = await import(moduleURL);

test('Boolean display exhausts saved, inherited, draft and reset states', () => {
  for (const fallback of [false, true]) {
    for (const saved of [null, false, true]) {
      for (const draft of [undefined, null, false, true]) {
        assert.equal(
          effectiveBoolean(saved, fallback, false, draft),
          saved ?? fallback,
        );
        assert.equal(
          effectiveBoolean(saved, fallback, true, draft),
          draft ?? fallback,
        );
      }
    }
  }
});
