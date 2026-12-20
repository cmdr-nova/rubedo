// The live output choice: the global default in the shared ui settings and a
// session's own choice, against the real stores compiled with only their
// HTTP calls stubbed, plus the words each choice reads as.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const source = (file) =>
  readFile(new URL(`../../../src/lib/${file}`, import.meta.url), 'utf8');
const resolveImports = (code, imports) =>
  code.replace(
    /from (['"])(.*?)\1/g,
    (_, _quote, path) =>
      `from ${JSON.stringify(imports.get(path) ?? import.meta.resolve(path))}`,
  );
const strip = async (file) =>
  stripTypeScriptTypes(await source(file), { mode: 'transform' });
const compile = async (file) =>
  compileModule(await strip(file), {
    filename: file.replace('.ts', '.js'),
    generate: 'client',
  }).js.code;

const apiURL = moduleURL(`
  export class ApiError extends Error {
    constructor(status, code, message) { super(message); this.status = status; this.code = code; }
  }
  export const calls = { settings: [], reads: [], configures: [] };
  export const replies = { settings: [], groups: [], configs: [], configures: [] };
  export function reset() {
    for (const list of Object.values(calls)) list.length = 0;
    for (const list of Object.values(replies)) list.length = 0;
  }
  const next = async (list) => {
    const reply = list.shift();
    if (typeof reply === 'function') return reply();
    if (reply instanceof Error) throw reply;
    return reply;
  };
  export function readSettingsGroup(group) { calls.reads.push(group); return next(replies.groups); }
  export function patchSettingsGroup(group, etag, patch) {
    calls.settings.push({ group, etag, patch });
    return next(replies.settings);
  }
  export function readSessionConfiguration(id) { calls.reads.push(id); return next(replies.configs); }
  export function configureSession(id, change, etag) {
    calls.configures.push({ id, change, etag });
    return next(replies.configures);
  }
`);
const api = await import(apiURL);
const liveURL = moduleURL(await strip('settings/live-output.ts'));
const live = await import(liveURL);
const { uiSettings } = await import(
  moduleURL(
    resolveImports(
      await compile('settings/ui-settings.svelte.ts'),
      new Map([
        ['../api', apiURL],
        ['./live-output', liveURL],
      ]),
    ),
  )
);
globalThis.__applied = [];
const { sessionLiveOutput } = await import(
  moduleURL(
    resolveImports(
      await compile('chat/live-output.svelte.ts'),
      new Map([
        ['../api', apiURL],
        [
          '../sessions/sessions.svelte',
          moduleURL(
            'export const sessions = { applyConfiguration: (r) => globalThis.__applied.push(r) };',
          ),
        ],
      ]),
    ),
  )
);

const ui = (value, etag) => ({
  etag,
  value: { thinking: true, tools: true, dismissed_notices: [], ...value },
});
const stale = () =>
  new api.ApiError(412, 'precondition_failed', 'settings changed');
const config = (id, live_output, etag) => ({
  etag,
  value: { id, live_output },
});

test('a session offers default named after the global value, then the three paces', () => {
  const choices = live.sessionLiveOutputChoices('off');
  assert.deepEqual(
    choices.map((choice) => [choice.value, choice.label]),
    [
      [null, 'default (off)'],
      ['stream', 'stream'],
      ['capped', 'capped'],
      ['off', 'off'],
    ],
  );
  for (const choice of choices) assert.ok(choice.help.length > 0);
});

test('/live-output answers read as one line for a read and for a change', () => {
  assert.equal(
    live.liveOutputAnswer({ id: 's', live_output: 'off' }, 'capped'),
    'live output: off for this session (replies appear when they finish, tool progress stays live)',
  );
  // A session following the default may leave the field out entirely.
  assert.equal(
    live.liveOutputAnswer({ id: 's' }, 'stream'),
    'live output: stream from the settings (every frame)',
  );
  assert.equal(
    live.liveOutputAnswer(
      { resource: { etag: '"2"', value: { live_output: null } } },
      'capped',
    ),
    'live output: capped from the settings (slow preview past 200 tok/s)',
  );
});

test('the ui settings read capped when live output was never set', async () => {
  api.reset();
  api.replies.groups.push(ui({ assistant_name: 'bunny' }, '"u1"'));
  await uiSettings.refresh();
  assert.equal(uiSettings.liveOutput, 'capped');
  assert.equal(uiSettings.name, 'bunny');
  assert.equal(uiSettings.etag, '"u1"');
});

test('name and live output save against the one validator of the ui group', async () => {
  api.reset();
  api.replies.groups.push(ui({}, '"u1"'));
  await uiSettings.refresh();
  api.replies.settings.push(ui({ assistant_name: 'bunny' }, '"u2"'));
  assert.equal(await uiSettings.saveName(' bunny ', '"u1"'), true);
  api.replies.settings.push(
    ui({ assistant_name: 'bunny', live_output: 'off' }, '"u3"'),
  );
  assert.equal(await uiSettings.save({ live_output: 'off' }), true);
  assert.deepEqual(api.calls.settings, [
    { group: 'ui', etag: '"u1"', patch: { assistant_name: 'bunny' } },
    { group: 'ui', etag: '"u2"', patch: { live_output: 'off' } },
  ]);
  assert.equal(uiSettings.liveOutput, 'off');
  assert.equal(uiSettings.etag, '"u3"');
});

test('a stale live output save reads the group again and reports it', async () => {
  api.reset();
  api.replies.groups.push(ui({ live_output: 'stream' }, '"u1"'));
  await uiSettings.refresh();
  api.replies.settings.push(stale());
  api.replies.groups.push(ui({ live_output: 'capped' }, '"u9"'));
  assert.equal(await uiSettings.save({ live_output: 'off' }), false);
  assert.equal(uiSettings.liveOutput, 'capped');
  assert.equal(uiSettings.etag, '"u9"');
  assert.match(uiSettings.error, /settings changed/);
  assert.equal(uiSettings.saving, false);
});

test('a session choice saves with If-Match and updates the session record', async () => {
  api.reset();
  globalThis.__applied.length = 0;
  api.replies.configs.push(config('s1', null, '"c1"'));
  await sessionLiveOutput.read('s1');
  assert.deepEqual(sessionLiveOutput.get('s1'), {
    etag: '"c1"',
    choice: null,
    saving: false,
    error: '',
  });
  const saved = {
    url: '/sessions/s1/configuration',
    ...config('s1', 'off', '"c2"'),
  };
  api.replies.configures.push(saved);
  await sessionLiveOutput.choose('s1', 'off');
  assert.deepEqual(api.calls.configures, [
    { id: 's1', change: { live_output: 'off' }, etag: '"c1"' },
  ]);
  assert.deepEqual(globalThis.__applied, [saved]);
  assert.equal(sessionLiveOutput.get('s1').choice, 'off');
  assert.equal(sessionLiveOutput.get('s1').etag, '"c2"');

  // Choosing default sends null, which follows the settings again.
  api.replies.configures.push(config('s1', null, '"c3"'));
  await sessionLiveOutput.choose('s1', null);
  assert.deepEqual(api.calls.configures.at(-1), {
    id: 's1',
    change: { live_output: null },
    etag: '"c2"',
  });
  assert.equal(sessionLiveOutput.get('s1').choice, null);

  // The choice already shown sends nothing.
  await sessionLiveOutput.choose('s1', null);
  assert.equal(api.calls.configures.length, 2);
});

test('a refused session choice reads the configuration again and says why', async () => {
  api.reset();
  api.replies.configs.push(config('s2', 'stream', '"c1"'));
  await sessionLiveOutput.read('s2');
  api.replies.configures.push(
    new api.ApiError(
      412,
      'precondition_failed',
      'Session configuration changed.',
    ),
  );
  api.replies.configs.push(config('s2', 'capped', '"c5"'));
  await sessionLiveOutput.choose('s2', 'off');
  assert.deepEqual(sessionLiveOutput.get('s2'), {
    etag: '"c5"',
    choice: 'capped',
    saving: false,
    error: 'Session configuration changed.',
  });
});

test('a read that answers after a save started does not undo the choice', async () => {
  api.reset();
  api.replies.configs.push(config('s3', null, '"c1"'));
  await sessionLiveOutput.read('s3');
  let answerRead;
  api.replies.configs.push(
    () => new Promise((resolve) => (answerRead = resolve)),
  );
  const reading = sessionLiveOutput.read('s3');
  api.replies.configures.push(config('s3', 'off', '"c2"'));
  await sessionLiveOutput.choose('s3', 'off');
  answerRead(config('s3', null, '"c1"'));
  await reading;
  assert.equal(sessionLiveOutput.get('s3').choice, 'off');
  assert.equal(sessionLiveOutput.get('s3').etag, '"c2"');
});
