// The picker sends a full Choice, so a catalog model without effort must not
// inherit the old model's effort. Synthetic rows still have unknown metadata.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import vm from 'node:vm';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/modelEffort.ts', import.meta.url), 'utf8'));
const { nextModelEffort } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
const choice = await readFile(new URL('../src/lib/ModelChoice.svelte', import.meta.url), 'utf8');
const picker = await readFile(new URL('../src/lib/chat/ModelPicker.svelte', import.meta.url), 'utf8');
const queueSource = stripTypeScriptTypes(await readFile(new URL('../src/lib/chat/model-choice-queue.ts', import.meta.url), 'utf8'));
const queueFunctions = await import(`data:text/javascript;base64,${Buffer.from(queueSource).toString('base64')}`);

function extract(text, start, end) {
  const from = text.indexOf(start);
  const to = text.indexOf(end, from);
  assert.ok(from >= 0 && to > from, `component functions found: ${start}`);
  return stripTypeScriptTypes(text.slice(from, to));
}

// Run the real component functions without mounting or contacting a provider.
const selection = extract(choice, '  function nextEffortFor(', '  function selectEffort(');
const rows = extract(choice, '  function rowsOf(', '  const orderedProfiles');
const save = extract(picker, '  function save(', '  function retry(');
const controller = await readFile(new URL('../src/lib/chat/model-choice-state.svelte.ts', import.meta.url), 'utf8');
const api = await readFile(new URL('../src/lib/api.ts', import.meta.url), 'utf8');
const errorClass = api.slice(api.indexOf('export class ApiError'), api.indexOf('async function request')).replace('export class', 'class');
const laneSource = stripTypeScriptTypes(`${errorClass}\n${controller.replace(/^import .*;\n/gm, '').replace('export function acquireModelChoice', 'function acquireModelChoice')}`, { mode: 'transform' });
async function settle() { for (let i = 0; i < 8; i++) await Promise.resolve(); }
const row = (id, efforts) => ({ id, efforts: efforts.map((id) => ({ id })) });

function selector({ destination = 'current', available = [], current = 'high', profileDefault = 'high', catalog = true } = {}) {
  const selected = row('target', available);
  const patches = [];
  const context = {
    nextModelEffort, ...queueFunctions, $state: { raw: (value) => value },
    popupScope: {}, open: true,
    profile: 'current', model: 'old', effort: current,
    currentProfile: 'current', currentModel: 'old',
    all: [{ id: 'current', model: 'old', effort: 'high' }, { id: 'other', model: 'target', effort: profileDefault }],
    byProfile: catalog ? { [destination]: [selected] } : {},
    session: { id: 'test-session' }, busy: () => false,
    configureSession: async (id, patch) => patches.push({ id, ...patch }),
    sessions: { refresh: async () => {} },
  };
  // Evaluate the callback used by ModelPicker, not a replacement Choice builder.
  const callback = picker.match(/onpick=\{(\(p, m, e\) => save\(p, m, e, true\))\}/)?.[1];
  assert.ok(callback, 'ModelPicker forwards the selected effort to save');
  vm.runInNewContext(`${laneSource}
const binding = acquireModelChoice('test-session', false);
this.binding = binding;
${save}
const onpick = ${callback};
${rows}
${selection}
this.selectRow = selectRow; this.rowsOf = rowsOf;`, context);
  return { context, selected, patches };
}

test('known high effort to an explicitly empty catalog model sends a null full Choice', async () => {
  const { context, selected, patches } = selector();
  context.selectRow('current', selected);
  assert.equal(context.effort, null, 'the bound effort clears');
  assert.equal(context.binding.lane.queue.pending.choice.effort, null, 'the queued Choice also clears');
  await settle();
  assert.deepEqual(patches, [{ id: 'test-session', provider_profile: 'current', model: 'target', effort: null }]);
});

test('cross-profile high default cannot override an explicitly empty catalog list', async () => {
  const { context, selected, patches } = selector({ destination: 'other' });
  context.selectRow('other', selected);
  assert.equal(context.effort, null);
  await settle();
  assert.deepEqual(patches, [{ id: 'test-session', provider_profile: 'other', model: 'target', effort: null }]);
});

test('nonempty lists preserve a supported current effort before the profile default', () => {
  assert.equal(nextModelEffort(['low', 'medium', 'high'], 'low', 'high', false), 'low');
  assert.equal(nextModelEffort(['low', 'high'], 'unsupported', 'high', false), 'high');
  assert.equal(nextModelEffort(['low', 'high'], null, 'high', true), 'high');
});

test('nonempty lists prefer medium, then the first supported effort, without guessing', () => {
  assert.equal(nextModelEffort(['low', 'medium', 'high'], 'unsupported', 'max', false), 'medium');
  assert.equal(nextModelEffort(['off', 'low'], 'unsupported', 'max', true), 'off');
  assert.equal(nextModelEffort(['vendor-level'], null, null, true), 'vendor-level');
  assert.equal(nextModelEffort([], null, 'medium', false), null);
});

test('unavailable metadata preserves same-profile effort and cross-profile default fallback', () => {
  assert.equal(nextModelEffort(null, 'high', 'low', true), 'high');
  assert.equal(nextModelEffort(null, 'high', 'low', false), 'low');
  assert.equal(nextModelEffort(null, 'high', null, false), 'high');
  assert.equal(nextModelEffort(null, null, null, false), null);
});

test('synthetic default/current rows retain the existing metadata-unavailable behavior', () => {
  for (const byProfile of [{}, { current: [], other: [] }]) {
    const { context } = selector({ catalog: false, profileDefault: 'low' });
    context.byProfile = byProfile; // loading, failed, or catalog omitted the configured model
    const current = context.rowsOf(context.all[0]).find((model) => model.id === 'old');
    assert.equal(current.source, 'seed');
    context.selectRow('current', current);
    assert.equal(context.effort, 'high');
    const other = context.rowsOf(context.all[1]).find((model) => model.id === 'target');
    context.selectRow('other', other);
    assert.equal(context.effort, 'low');
  }
});

test('a loaded record stays authoritative even when its source says seed', () => {
  const { context, selected } = selector();
  selected.source = 'seed';
  context.selectRow('current', selected);
  assert.equal(context.effort, null);
});
