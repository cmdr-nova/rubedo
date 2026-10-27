// The daemon pages a profile's catalogue; a picker that reads one page lacks
// every model after it. The walk runs in the browser, outside daemon E2E.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/api.ts', import.meta.url), 'utf8'), { mode: 'transform' });
const { models } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);

const model = (id) => ({ id, label: id, efforts: [] });

test('models follows the catalogue to its last page, in order, one request per page', async () => {
  const pages = {
    '': { items: [model('aion-labs/aion-2.0'), model('amazon/nova-pro-v1')], next: 'page-two' },
    'page-two': { items: [model('bytedance-seed/seed-2.0-mini')], next: 'page three' },
    'page three': { items: [model('deepseek/deepseek-v4.1-flash')], next: null },
  };
  const requested = [];
  const fetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    requested.push(url);
    const next = new URL(url, 'http://albedo').searchParams.get('next') ?? '';
    return { ok: true, status: 200, json: async () => pages[next] };
  };
  try {
    const found = await models('openrouter');
    assert.deepEqual(found.map((m) => m.id), ['aion-labs/aion-2.0', 'amazon/nova-pro-v1', 'bytedance-seed/seed-2.0-mini', 'deepseek/deepseek-v4.1-flash']);
    assert.deepEqual(requested, [
      '/api/models?provider_profile=openrouter',
      '/api/models?provider_profile=openrouter&next=page-two',
      '/api/models?provider_profile=openrouter&next=page%20three',
    ]);
  } finally {
    globalThis.fetch = fetch;
  }
});
