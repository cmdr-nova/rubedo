// Creation response loss cannot be tested by daemon E2E; exercise the real web API request/recovery path.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from './property.mjs';

const source = stripTypeScriptTypes(
  (
    await readFile(new URL('../src/lib/api.ts', import.meta.url), 'utf8')
  ).replace(/^import type .*;\n/gm, ''),
  { mode: 'transform' },
);
function apiModuleUrl(
  transport = import.meta.resolve('../src/lib/transport.ts'),
) {
  return `data:text/javascript;base64,${Buffer.from(
    source
      .replace(
        "'openapi-fetch'",
        JSON.stringify(import.meta.resolve('openapi-fetch')),
      )
      .replace("'./transport'", JSON.stringify(transport)),
  ).toString('base64')}`;
}
const { createSession, ApiError } = await import(apiModuleUrl());

const choice = {
  provider_profile: 'codex',
  model: 'gpt-6-sol',
  effort: 'high',
  cyber_access: 'daybreak_blue',
};
const intent = { kind: 'new', workspace: '/project', name: null, ...choice };
const existing = { id: 'fixed-id', creation: { submitted: intent } };
const response = (status, body, headers = {}) => ({
  ok: status >= 200 && status < 300,
  status,
  statusText: 'rejected',
  headers: new Headers(headers),
  json: async () => body,
});

for (const lost of [true, false])
  test(`create recovers exact persisted intent after ${lost ? 'lost response' : '412 retry'}`, async (t) => {
    const seen = [];
    globalThis.fetch = async (url, init) => {
      seen.push({ url, init });
      if (init.method === 'PUT')
        return lost
          ? Promise.reject(new TypeError('response lost'))
          : response(412, { code: 'precondition_failed' });
      return response(200, existing);
    };
    t.after(() => {
      delete globalThis.fetch;
    });
    assert.equal(await createSession('/project', choice, 'fixed-id'), existing);
    assert.deepEqual(
      seen.map(({ url }) => url),
      ['/api/sessions/fixed-id', '/api/sessions/fixed-id?tail=0'],
    );
    assert.equal(seen[0].init.headers['if-none-match'], '*');
    assert.deepEqual(JSON.parse(seen[0].init.body), {
      kind: 'new',
      workspace: '/project',
      ...choice,
    });
  });

test('different persisted Blue intent cannot be claimed by Standard retry', async (t) => {
  globalThis.fetch = async (_, init) =>
    init.method === 'PUT'
      ? response(412, { code: 'precondition_failed' })
      : response(200, existing);
  t.after(() => {
    delete globalThis.fetch;
  });
  await assert.rejects(
    createSession('/project', { ...choice, cyber_access: null }, 'fixed-id'),
    (error) => error instanceof ApiError && error.status === 412,
  );
});

test('failed creation without persisted receipt remains failed', async (t) => {
  globalThis.fetch = async (_, init) =>
    init.method === 'PUT'
      ? response(503, { code: 'capability_unavailable' })
      : response(404, { code: 'not_found' });
  t.after(() => {
    delete globalThis.fetch;
  });
  await assert.rejects(
    createSession('/project', choice, 'fixed-id'),
    (error) => error instanceof ApiError && error.status === 503,
  );
});

for (const savedPersona of ['reviewer', 'other-persona', null])
  test(`persona recovery requires matching persisted persona (${savedPersona})`, async (t) => {
    const saved = {
      ...existing,
      creation: { submitted: { ...intent, persona: savedPersona } },
    };
    globalThis.fetch = async (_, init) =>
      init.method === 'PUT'
        ? response(412, { code: 'precondition_failed' })
        : response(200, saved);
    t.after(() => {
      delete globalThis.fetch;
    });
    if (savedPersona === 'reviewer')
      assert.deepEqual(
        await createSession('/project', choice, 'fixed-id', 'reviewer'),
        saved,
      );
    else
      await assert.rejects(
        createSession('/project', choice, 'fixed-id', 'reviewer'),
        (error) => error instanceof ApiError && error.status === 412,
      );
  });

test('persona catalog calls retain the installed transport, scope, validator and refusal', async (t) => {
  const transportUrl = `${import.meta.resolve('../src/lib/transport.ts')}?persona-catalog-test`;
  const { installApiTransport } = await import(transportUrl);
  const pairedApi = await import(apiModuleUrl(transportUrl));
  const originalFetch = globalThis.fetch;
  globalThis.fetch = () => {
    throw new Error('persona operation bypassed its transport');
  };
  t.after(() => {
    globalThis.fetch = originalFetch;
  });
  const seen = [];
  let reply;
  installApiTransport({
    fetch: async (path, init) => {
      seen.push({ path, init });
      return reply;
    },
    socket: () => {
      throw new Error('unexpected socket');
    },
  });
  await check(
    fc.asyncProperty(
      fc.constantFrom('', '/project', 'user@host:/project'),
      fc.stringMatching(/^[a-z][a-z0-9_-]{0,9}$/),
      fc.integer({ min: 1, max: 10000 }),
      async (workspace, id, revision) => {
        seen.length = 0;
        const etag = `"r${revision}"`;
        const metadata = {
          id,
          revision,
          name: 'Reviewer',
          description: '',
          workspace,
          model: null,
          effort: null,
          source: `/personas/${id}.md`,
        };
        const detail = {
          ...metadata,
          instructions: 'Review carefully.',
          archived: false,
        };
        reply = response(200, { items: [metadata] });
        assert.deepEqual(await pairedApi.personas(workspace), [metadata]);
        reply = response(200, detail, { etag });
        assert.deepEqual(await pairedApi.personaWithEtag(workspace, id), {
          value: detail,
          etag,
        });
        reply = response(204, undefined);
        await pairedApi.archivePersona(workspace, id, etag);
        reply = response(412, {
          status: 412,
          code: 'precondition_failed',
          detail: 'stale',
        });
        await assert.rejects(
          pairedApi.archivePersona(workspace, id, etag),
          (error) =>
            error instanceof pairedApi.ApiError &&
            error.status === 412 &&
            error.code === 'precondition_failed',
        );
        const paths = [
          '/extensions/personas/items',
          ...Array(3).fill(`/extensions/personas/items/${id}`),
        ];
        const methods = ['GET', 'GET', 'DELETE', 'DELETE'];
        assert.equal(seen.length, paths.length);
        for (const [index, call] of seen.entries()) {
          const url = new URL(call.path, 'https://transport.invalid');
          assert.equal(url.pathname, paths[index]);
          assert.equal(url.searchParams.get('workspace'), workspace);
          assert.equal(call.init.method, methods[index]);
          if (index >= 2)
            assert.equal(new Headers(call.init.headers).get('if-match'), etag);
        }
      },
    ),
    40,
  );
});
