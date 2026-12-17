// The batch content route answers each selector it is given, so a repeated
// one returns its parts twice and the client would join them into doubled
// text. A settled tool call is one entry, so a caller naming its call and its
// result can name the same entry twice; the read must ask for each once.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const typeless = async (path) =>
  stripTypeScriptTypes(
    (await readFile(new URL(path, import.meta.url), 'utf8')).replace(
      /^import type .*;\n/gm,
      '',
    ),
    { mode: 'transform' },
  );
const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const clientURL = moduleURL(
  (await typeless('../../../src/lib/api/client.ts'))
    .replace(
      "'openapi-fetch'",
      JSON.stringify(import.meta.resolve('openapi-fetch')),
    )
    .replace(
      "'./transport'",
      JSON.stringify(import.meta.resolve('../../../src/lib/api/transport.ts')),
    ),
);
const api = await import(
  moduleURL(
    (await typeless('../../../src/lib/api/sessions.ts'))
      .replace("'./client'", JSON.stringify(clientURL))
      .replace(
        "'./session-filter'",
        JSON.stringify(
          import.meta.resolve('../../../src/lib/api/session-filter.ts'),
        ),
      ),
  )
);

test('a repeated selector is read once, so its fields are not doubled', async (t) => {
  const asked = [];
  t.after(() => delete globalThis.fetch);
  globalThis.fetch = async (url) => {
    const query = new URL(String(url), 'http://albedo.invalid').searchParams;
    asked.push(query.get('entries'));
    // The route answers every selector it is given, in order.
    const parts = query
      .get('entries')
      .split(',')
      .map((spec) => {
        const [entry_id, field] = spec.split(':');
        return { entry_id, field, text: `${field}-text` };
      });
    return { ok: true, status: 200, json: async () => ({ parts, next: null }) };
  };
  const fields = await api.readContentBatch('session', [
    'tool:arguments',
    'tool:arguments',
    'tool:result',
  ]);
  assert.deepEqual(asked, ['tool:arguments,tool:result']);
  assert.deepEqual(fields.get('tool'), {
    arguments: 'arguments-text',
    result: 'result-text',
  });
});
