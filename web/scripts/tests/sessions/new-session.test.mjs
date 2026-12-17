// Creation response loss cannot be tested by daemon E2E; exercise the real web API request/recovery path.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const typeless = async (path) =>
  stripTypeScriptTypes(
    (await readFile(new URL(path, import.meta.url), 'utf8')).replace(
      /^import type .*;\n/gm,
      '',
    ),
    { mode: 'transform' },
  );
const clientSource = await typeless('../../../src/lib/api/client.ts');
const sessionsSource = await typeless('../../../src/lib/api/sessions.ts');
const modelsSource = await typeless('../../../src/lib/api/models.ts');
function apiModuleUrl(
  transport = import.meta.resolve('../../../src/lib/api/transport.ts'),
) {
  const clientURL = moduleURL(
    clientSource
      .replace(
        "'openapi-fetch'",
        JSON.stringify(import.meta.resolve('openapi-fetch')),
      )
      .replace("'./transport'", JSON.stringify(transport)),
  );
  const sessionsURL = moduleURL(
    sessionsSource
      .replace("'./client'", JSON.stringify(clientURL))
      .replace(
        "'./session-filter'",
        JSON.stringify(
          import.meta.resolve('../../../src/lib/api/session-filter.ts'),
        ),
      ),
  );
  const modelsURL = moduleURL(
    modelsSource.replace("'./client'", JSON.stringify(clientURL)),
  );
  return moduleURL(
    `export * from ${JSON.stringify(clientURL)};\nexport * from ${JSON.stringify(sessionsURL)};\nexport * from ${JSON.stringify(modelsURL)};`,
  );
}
const { createSession, defaultsForPersona, promptsForPersona, ApiError } =
  await import(apiModuleUrl());

const personaHelperSource = stripTypeScriptTypes(
  (
    await readFile(
      new URL(
        '../../../src/lib/sessions/newSessionPersona.ts',
        import.meta.url,
      ),
      'utf8',
    )
  ).replace(/^import type .*;\n/gm, ''),
  { mode: 'transform' },
);
const {
  isPersonaSelectionBlocked,
  resolvedPersonaEffort,
  resolvedPersonaModel,
  syncResolvedPersonaRow,
} = await import(
  `data:text/javascript;base64,${Buffer.from(personaHelperSource).toString('base64')}`
);

test('catalog prompt values retain exact scope and authored content without preset defaults', () => {
  check(
    fc.property(
      fc.constantFrom('', '/project', 'user@host:/project'),
      fc.string({ maxLength: 64 }),
      fc.boolean(),
      (workspace, text, customCompaction) => {
        const instructions = ` \nLiteral ${text}\n `;
        const compaction = customCompaction
          ? { mode: 'augment', instructions: 'Keep decisions.' }
          : null;
        const definition = Object.freeze({
          id: 'reviewer',
          name: 'Reviewer',
          revision: 3,
          workspace,
          source: '/library/reviewer.md',
          instructions,
          compaction,
          model: 'codex/gpt-6-sol',
          effort: 'high',
        });
        assert.deepEqual(promptsForPersona(definition), {
          system: instructions,
          compaction,
          sources: [
            {
              name: definition.name,
              path: definition.source,
              workspace,
              id: definition.id,
              revision: definition.revision,
            },
          ],
        });
      },
    ),
  );
});

test('persona defaults split qualified hints and preserve bare model IDs', () => {
  check(
    fc.property(
      fc.constantFrom('qualified', 'bare'),
      fc
        .string({ minLength: 1, maxLength: 32 })
        .filter((value) => !value.includes('/')),
      fc.option(fc.constantFrom('low', 'medium', 'high'), { nil: null }),
      (kind, model, effort) => {
        const persona = {
          model: kind === 'qualified' ? `codex/${model}` : model,
          effort,
        };
        const expected =
          kind === 'qualified'
            ? { provider_profile: 'codex', model }
            : { model };
        if (effort !== null) expected.effort = effort;
        assert.deepEqual(defaultsForPersona(persona), expected);
      },
    ),
  );
});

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

test('identity-only create recovers after a lost response', async (t) => {
  const identity = 'Moss';
  const saved = {
    ...existing,
    creation: { submitted: { ...intent, assistant_name: identity } },
  };
  const seen = [];
  globalThis.fetch = async (url, init) => {
    seen.push({ url, init });
    if (init.method === 'PUT')
      return Promise.reject(new TypeError('response lost'));
    return response(200, saved);
  };
  t.after(() => {
    delete globalThis.fetch;
  });

  assert.equal(
    await createSession('/project', choice, 'fixed-id', undefined, identity),
    saved,
  );
  assert.deepEqual(JSON.parse(seen[0].init.body), {
    kind: 'new',
    workspace: '/project',
    ...choice,
    assistant_name: identity,
  });
});

for (const persona of [null, 'reviewer'])
  test(`retired persona receipt (${persona}) cannot prove generic creation intent`, async (t) => {
    const legacy = {
      ...existing,
      creation: { submitted: { ...intent, persona } },
    };
    globalThis.fetch = async (_, init) =>
      init.method === 'PUT'
        ? response(412, { code: 'precondition_failed' })
        : response(200, legacy);
    t.after(() => {
      delete globalThis.fetch;
    });
    await assert.rejects(
      createSession('/project', choice, 'fixed-id'),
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

const prompts = {
  system: 'Be concise.',
  compaction: null,
  sources: [
    {
      name: 'Reviewer',
      path: '/project/.albedo/personas/reviewer.md',
      workspace: '/project',
      id: 'reviewer',
      revision: 3,
    },
  ],
};

for (const [label, requestedPrompts, savedPrompts] of [
  [
    'minimal system object',
    { system: 'Be concise.' },
    { system: 'Be concise.', compaction: null, sources: [] },
  ],
  [
    'reordered fields and omitted source optionals',
    {
      sources: [{ path: '/project/prompt.md', name: 'Reviewer' }],
      system: 'Be concise.',
    },
    {
      sources: [
        {
          name: 'Reviewer',
          path: '/project/prompt.md',
          workspace: null,
          id: null,
          revision: null,
        },
      ],
      compaction: null,
      system: 'Be concise.',
    },
  ],
])
  test(`prompt recovery accepts canonical-equivalent ${label}`, async (t) => {
    const saved = {
      ...existing,
      creation: {
        submitted: {
          ...intent,
          prompts: savedPrompts,
          assistant_name: null,
        },
      },
    };
    globalThis.fetch = async (_, init) =>
      init.method === 'PUT'
        ? response(412, { code: 'precondition_failed' })
        : response(200, saved);
    t.after(() => {
      delete globalThis.fetch;
    });
    assert.equal(
      await createSession('/project', choice, 'fixed-id', requestedPrompts),
      saved,
    );
  });

for (const [label, requestedPrompts, savedPrompts] of [
  [
    'different system text',
    { system: 'Be concise.' },
    { system: 'Be verbose.', compaction: null, sources: [] },
  ],
  [
    'different compaction policy',
    {
      system: 'Be concise.',
      compaction: { mode: 'augment', instructions: 'Summarize.' },
    },
    {
      system: 'Be concise.',
      compaction: { mode: 'replace_system', instructions: 'Summarize.' },
      sources: [],
    },
  ],
  [
    'different source',
    { system: 'Be concise.', sources: [{ name: 'Reviewer', path: '/one' }] },
    {
      system: 'Be concise.',
      compaction: null,
      sources: [
        {
          name: 'Reviewer',
          path: '/two',
          workspace: null,
          id: null,
          revision: null,
        },
      ],
    },
  ],
  [
    'unknown input field',
    { system: 'Be concise.', extra: 'must not be ignored' },
    { system: 'Be concise.', compaction: null, sources: [] },
  ],
])
  test(`prompt recovery rejects ${label}`, async (t) => {
    const saved = {
      ...existing,
      creation: {
        submitted: {
          ...intent,
          prompts: savedPrompts,
          assistant_name: null,
        },
      },
    };
    globalThis.fetch = async (_, init) =>
      init.method === 'PUT'
        ? response(412, { code: 'precondition_failed' })
        : response(200, saved);
    t.after(() => {
      delete globalThis.fetch;
    });
    await assert.rejects(
      createSession('/project', choice, 'fixed-id', requestedPrompts),
      (error) => error instanceof ApiError && error.status === 412,
    );
  });

for (const [savedPrompts, savedName] of [
  [prompts, 'Reviewer'],
  [prompts, 'Different name'],
  [null, null],
])
  test(`prompt recovery requires matching persisted value (${savedName})`, async (t) => {
    const saved = {
      ...existing,
      creation: {
        submitted: {
          ...intent,
          prompts: savedPrompts,
          assistant_name: savedName,
        },
      },
    };
    globalThis.fetch = async (_, init) =>
      init.method === 'PUT'
        ? response(412, { code: 'precondition_failed' })
        : response(200, saved);
    t.after(() => {
      delete globalThis.fetch;
    });
    if (savedPrompts === prompts && savedName === 'Reviewer')
      assert.deepEqual(
        await createSession(
          '/project',
          choice,
          'fixed-id',
          prompts,
          'Reviewer',
        ),
        saved,
      );
    else
      await assert.rejects(
        createSession('/project', choice, 'fixed-id', prompts, 'Reviewer'),
        (error) => error instanceof ApiError && error.status === 412,
      );
  });

test('persona catalog calls retain the installed transport, scope, validator and refusal', async (t) => {
  const transportUrl = `${import.meta.resolve('../../../src/lib/api/transport.ts')}?persona-catalog-test`;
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

test('launcher persona defaults come solely from resolved detail and block while resolving', () => {
  const modelArb = fc.option(
    fc.constantFrom('codex/model-a', 'codex/model-b', 'claude/sonnet'),
    { nil: null },
  );
  const effortArb = fc.option(fc.constantFrom('low', 'medium', 'high'), {
    nil: null,
  });
  check(
    fc.property(
      modelArb,
      effortArb,
      modelArb,
      effortArb,
      fc.boolean(),
      fc.boolean(),
      (
        staleModel,
        staleEffort,
        freshModel,
        freshEffort,
        loading,
        resolving,
      ) => {
        const staleRow = {
          id: 'reviewer',
          revision: 1,
          name: 'Reviewer v1',
          description: 'old',
          workspace: '/project',
          model: staleModel,
          effort: staleEffort,
          source: '/project/.albedo/personas/reviewer.md',
        };
        const freshDetail = {
          ...staleRow,
          revision: 2,
          name: 'Reviewer v2',
          description: 'new',
          model: freshModel,
          effort: freshEffort,
          instructions: 'V2 instructions',
          body: 'V2 instructions',
          includes: [],
          compaction: null,
          archived: false,
        };

        // Before detail arrives, no stale default leaks through.
        assert.equal(resolvedPersonaModel(null), null);
        assert.equal(resolvedPersonaEffort(null), 'inherit');

        // Once detail resolves, defaults match revision 2 regardless of revision 1.
        assert.equal(resolvedPersonaModel(freshDetail), freshModel);
        assert.equal(
          resolvedPersonaEffort(freshDetail),
          freshEffort ?? 'inherit',
        );

        // Model/effort selection is blocked while loading, resolving, or missing detail.
        assert.equal(
          isPersonaSelectionBlocked({
            loading,
            resolving,
            personaId: 'reviewer',
            detail: null,
          }),
          true,
        );
        assert.equal(
          isPersonaSelectionBlocked({
            loading: false,
            resolving: true,
            personaId: 'reviewer',
            detail: freshDetail,
          }),
          true,
        );
        assert.equal(
          isPersonaSelectionBlocked({
            loading: false,
            resolving: false,
            personaId: 'reviewer',
            detail: freshDetail,
          }),
          false,
        );
        assert.equal(
          isPersonaSelectionBlocked({
            loading: false,
            resolving: false,
            personaId: '',
            detail: null,
          }),
          false,
        );

        // Syncing updates the dropdown row to revision 2 while leaving other rows intact.
        const other = { ...staleRow, id: 'other', name: 'Other' };
        const synced = syncResolvedPersonaRow([staleRow, other], freshDetail);
        assert.equal(synced[0].revision, 2);
        assert.equal(synced[0].name, 'Reviewer v2');
        assert.equal(synced[0].model, freshModel);
        assert.equal(synced[0].effort, freshEffort);
        assert.deepEqual(synced[1], other);
      },
    ),
  );
});
