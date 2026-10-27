// Shared picker state cannot be checked by daemon E2E: these races span
// browser component lifetimes. Run the actual controller with held fake PATCHes.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import vm from 'node:vm';

const queueSource = stripTypeScriptTypes(await readFile(new URL('../src/lib/chat/model-choice-queue.ts', import.meta.url), 'utf8'));
const queueFunctions = await import(`data:text/javascript;base64,${Buffer.from(queueSource).toString('base64')}`);
const controllerSource = await readFile(new URL('../src/lib/chat/model-choice-state.svelte.ts', import.meta.url), 'utf8');
const api = await readFile(new URL('../src/lib/api.ts', import.meta.url), 'utf8');
const errorClass = api.slice(api.indexOf('export class ApiError'), api.indexOf('async function request')).replace('export class', 'class');
const pickerSource = await readFile(new URL('../src/lib/chat/ModelPicker.svelte', import.meta.url), 'utf8');
const choice = (model, effort = 'high') => ({ provider_profile: 'local', model, effort });

function fixture() {
  const requests = [];
  const context = vm.createContext({
    ...queueFunctions,
    $state: { raw: (value) => value },
    configureSession: (sessionId, choice) => new Promise((resolve, reject) => requests.push({ sessionId, choice, resolve, reject })),
    sessions: { refresh: async () => {} },
  });
  const source = controllerSource.replace(/^import .*;\n/gm, '').replace('export function acquireModelChoice', 'function acquireModelChoice');
  vm.runInContext(stripTypeScriptTypes(`${errorClass}
${source}
this.acquire = acquireModelChoice; this.ApiError = ApiError;`, { mode: 'transform' }), context);
  // Await only already released fake completions; no network or timers.
  const settle = async () => { for (let i = 0; i < 8; i++) await Promise.resolve(); };
  return { requests, acquire: context.acquire, error: (code, message = code) => new context.ApiError(code === 'precondition_failed' ? 412 : 409, code, message), settle };
}

function picker(f, id = 'a', busy = false) {
  const context = vm.createContext({
    binding: f.acquire(id, busy), session: { id, busy }, busy: (session) => session.busy,
    popupScope: {}, open: true, profile: null, model: null, effort: null,
    shownProfile: 'local', shownModel: 'loaded', shownEffort: 'high',
  });
  const save = pickerSource.slice(pickerSource.indexOf('  function save('), pickerSource.indexOf('</script>'));
  const showAt = pickerSource.indexOf('  function show()');
  const show = pickerSource.slice(showAt, pickerSource.indexOf('  function clampX', showAt));
  vm.runInContext(stripTypeScriptTypes(`${save}
${show}`, { mode: 'transform' }), context);
  return { context, run: (source) => vm.runInContext(source, context) };
}

for (const busy of [false, true]) {
  test(`mount/duplicate header+inline observations (${busy ? 'busy' : 'idle'}) never write defaults`, () => {
    const f = fixture(), header = f.acquire('a', busy), meter = f.acquire('a', busy);
    assert.equal(header.lane, meter.lane);
    for (let i = 0; i < 5; i++) { header.observe(busy); meter.observe(busy); }
    assert.equal(f.requests.length, 0);
    header.release(); meter.release();
    assert.notEqual(f.acquire('a', busy).lane, header.lane, 'quiescent unreferenced lane prunes');
  });
}

test('busy queued null effort survives dock tear-off and header+inline issue one PATCH at idle', async () => {
  const f = fixture(), docked = f.acquire('a', true);
  docked.choose(choice('desired', null), true);
  docked.release();
  const header = f.acquire('a', true), meter = f.acquire('a', true);
  assert.equal(header.lane, docked.lane);
  assert.equal(header.lane.queue.pending.choice.effort, null);
  header.observe(false); meter.observe(false);
  assert.equal(f.requests.length, 1);
  assert.equal(f.requests[0].sessionId, 'a');
  assert.deepEqual(JSON.parse(JSON.stringify(f.requests[0].choice)), choice('desired', null));
  f.requests[0].resolve(); await f.settle();
  assert.equal(header.lane.queue.pending, null);
});

test('held inflight relocation serializes newer header choice and never closes released picker', async () => {
  const f = fixture(), docked = f.acquire('a', false);
  let oldClosed = 0, newClosed = 0;
  docked.choose(choice('first'), true, () => oldClosed++);
  docked.release();
  const header = f.acquire('a', false), meter = f.acquire('a', false);
  header.choose(choice('latest', null), false, () => newClosed++);
  header.observe(false); meter.observe(false);
  assert.equal(f.requests.length, 1);
  f.requests[0].resolve(); await f.settle();
  assert.equal(f.requests.length, 2);
  assert.equal(oldClosed, 0); assert.equal(newClosed, 0);
  assert.equal(f.requests[1].choice.model, 'latest');
  f.requests[1].resolve(); await f.settle();
  assert.equal(header.lane.queue.pending, null);
  assert.equal(newClosed, 0);
});

test('newer write pauses after zero-owner inflight completion, retains intent, resumes on remount', async () => {
  const f = fixture(), owner = f.acquire('a', false);
  owner.choose(choice('first'), true);
  owner.choose(choice('latest', null), false);
  owner.release();
  f.requests[0].resolve(); await f.settle();
  assert.equal(f.requests.length, 1);
  assert.equal(owner.lane.queue.pending.choice.model, 'latest');
  const again = f.acquire('a', false);
  assert.equal(again.lane, owner.lane);
  assert.equal(f.requests.length, 2);
  f.requests[1].resolve(); await f.settle();
  again.release();
  assert.notEqual(f.acquire('a', false).lane, again.lane);
});

test('busy rejection remains queued without idle-observation loop and retries once on shared busy→idle', async () => {
  const f = fixture(), a = f.acquire('a', false), b = f.acquire('a', false);
  a.choose(choice('desired'), true);
  f.requests[0].reject(f.error('session_busy')); await f.settle();
  for (let i = 0; i < 10; i++) { a.observe(false); b.observe(false); }
  assert.equal(f.requests.length, 1);
  a.observe(true); b.observe(true); a.observe(false); b.observe(false);
  assert.equal(f.requests.length, 2);
  f.requests[1].resolve(); await f.settle();
});

for (const code of ['invalid_model', 'precondition_failed', 'conflict', 'http_error', null]) {
  test(`earlier ${code ?? 'unknown'} failure preserves latest across zero-owner relocation; manual retry only`, async () => {
    const f = fixture(), old = f.acquire('a', false);
    old.choose(choice('first'), true); old.choose(choice('latest', null), false); old.release();
    f.requests[0].reject(code ? f.error(code) : new Error('connection lost')); await f.settle();
    const header = f.acquire('a', false), meter = f.acquire('a', false);
    assert.equal(header.lane, old.lane);
    assert.equal(header.lane.queue.pending.choice.model, 'latest');
    assert.match(header.lane.queue.problem, /previous model change failed.*latest choice is not saved/);
    header.observe(true); meter.observe(true); header.observe(false); meter.observe(false);
    assert.equal(f.requests.length, 1);
    meter.retry(); assert.equal(f.requests.length, 2);
    f.requests[1].resolve(); await f.settle();
    assert.equal(header.lane.queue.problem, '');
  });
}

for (const code of ['precondition_failed', null]) {
  test(`single ${code ?? 'unknown'} error stays visible across reopen/remount and explicit retry`, async () => {
    const f = fixture(), old = picker(f);
    old.run("save('local', 'desired', null, true)");
    f.requests[0].reject(code ? f.error(code, 'stale config') : new Error('connection lost')); await f.settle();
    const problem = old.context.binding.lane.queue.problem;
    old.run('open = false; show()');
    assert.equal(old.context.binding.lane.queue.problem, problem);
    old.context.binding.release();
    const next = picker(f);
    assert.equal(next.context.binding.lane.queue.problem, problem);
    next.run('retry()'); assert.equal(f.requests.length, 2);
    assert.equal(f.requests[1].choice.effort, null);
    f.requests[1].resolve(); await f.settle();
  });
}

test('completion closes only the mounted owner of the same popup action, not another picker', async () => {
  const f = fixture(), first = picker(f), second = picker(f);
  first.run("save('local', 'chosen', 'high', true)");
  f.requests[0].resolve(); await f.settle();
  assert.equal(first.context.open, false);
  assert.equal(second.context.open, true);
  first.run("open = true; save('local', 'other', null, true); show(); show()");
  f.requests[1].resolve(); await f.settle();
  assert.equal(first.context.open, true, 'old completion cannot close a reopened popup');
});

test('different session navigation retains old unsaved intent without cross-session close or redirect', async () => {
  const f = fixture(), old = picker(f, 'a'), next = picker(f, 'b');
  old.run("save('local', 'old', 'high', true)");
  old.context.binding.release();
  next.run("save('local', 'new', null, false)");
  assert.deepEqual(f.requests.map((r) => r.sessionId), ['a', 'b']);
  f.requests[0].reject(f.error('precondition_failed', 'old stale config')); await f.settle();
  assert.equal(next.context.open, true);
  assert.equal(next.context.binding.lane.queue.problem, '');
  assert.equal(next.context.binding.lane.queue.pending.choice.model, 'new');
  const oldAgain = f.acquire('a', false);
  assert.equal(oldAgain.lane.queue.pending.choice.model, 'old');
  assert.equal(oldAgain.lane.queue.problem, 'old stale config');
  assert.equal(f.requests.length, 2);
  f.requests[1].resolve(); await f.settle();
  assert.equal(next.context.binding.lane.queue.pending, null);
});
