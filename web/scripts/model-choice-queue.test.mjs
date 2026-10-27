import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/chat/model-choice-queue.ts', import.meta.url), 'utf8'));
const { choiceQueue, observeChoice, chooseModel, retryChoice, startChoice, finishChoice } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
const choice = (model, effort = 'high') => ({ provider_profile: 'local', model, effort });
const failure = (code, message = code ?? 'connection lost') => ({ code, message });

function start(queue) {
  const next = startChoice(queue);
  assert.notEqual(next, queue, 'exactly one request is ready');
  assert.equal(next.inflight, next.pending);
  return next;
}

// These are private picker states; no daemon, provider or live session is used.
test('mounting and observing idle/busy never applies a default model', () => {
  let queue = choiceQueue('a', false);
  assert.equal(startChoice(queue), queue);
  queue = observeChoice(queue, 'a', true);
  queue = observeChoice(queue, 'a', false);
  assert.equal(startChoice(queue), queue);
});

test('busy choice waits for idle and preserves all PATCH fields including null effort', () => {
  let queue = chooseModel(choiceQueue('a', true), choice('next', null), true);
  assert.equal(startChoice(queue), queue);
  queue = start(observeChoice(queue, 'a', false));
  assert.deepEqual(queue.inflight.choice, choice('next', null));
  assert.equal(queue.inflight.sessionId, 'a');
  const request = queue.inflight;
  queue = finishChoice(queue, request, null);
  assert.equal(queue.pending, null);
  assert.equal(queue.inflight, null);
  assert.equal(startChoice(queue), queue);
});

test('queued busy rejection retains desired choice without an idle retry loop', () => {
  let queue = chooseModel(choiceQueue('a', true), choice('next'), true);
  queue = start(observeChoice(queue, 'a', false));
  const request = queue.inflight;
  queue = finishChoice(queue, request, failure('session_busy'));
  assert.equal(queue.pending, request);
  assert.equal(queue.problem, '');
  for (let i = 0; i < 10; i++) {
    assert.equal(startChoice(queue), queue);
    assert.equal(observeChoice(queue, 'a', false), queue);
  }
  queue = observeChoice(queue, 'a', true);
  assert.equal(startChoice(queue), queue);
  queue = start(observeChoice(queue, 'a', false));
  assert.equal(queue.inflight, request);
});

test('explicit retry can retry session_busy while the observed session stays idle', () => {
  let queue = start(chooseModel(choiceQueue('a', false), choice('next'), false));
  queue = finishChoice(queue, queue.inflight, failure('session_busy'));
  const pending = queue.pending;
  queue = start(retryChoice(queue));
  assert.equal(queue.inflight, pending);
});

for (const [status, code] of [[400, 'invalid_model'], [412, 'precondition_failed'], [409, 'conflict'], [409, 'http_error'], [0, null]]) {
  test(`${status}/${code}: nonbusy or unknown failure stays visible, keeps choice and never auto-retries`, () => {
    let queue = start(chooseModel(choiceQueue('a', false), choice('next'), true));
    const request = queue.inflight;
    queue = finishChoice(queue, request, failure(code, `Failed ${status}`));
    assert.equal(queue.pending, request);
    assert.equal(queue.problem, `Failed ${status}`);
    assert.equal(startChoice(queue), queue);
    queue = observeChoice(queue, 'a', true);
    queue = observeChoice(queue, 'a', false);
    assert.equal(startChoice(queue), queue);
    assert.equal(queue.problem, `Failed ${status}`);
    queue = start(retryChoice(queue));
    assert.equal(queue.inflight, request);
  });
}

for (const result of [null, failure('session_busy')]) {
  test(`rapid newer selection survives older completion (${result?.code ?? 'success'}) without overlapping PATCHes`, () => {
    let queue = start(chooseModel(choiceQueue('a', false), choice('first'), true));
    const first = queue.inflight;
    queue = chooseModel(queue, choice('latest', null), false);
    const latest = queue.pending;
    assert.equal(startChoice(queue), queue);
    queue = finishChoice(queue, first, result);
    assert.equal(queue.pending, latest);
    assert.deepEqual(queue.pending.choice, choice('latest', null));
    assert.equal(queue.problem, '');
    queue = start(queue);
    assert.equal(queue.inflight, latest);
    assert.equal(finishChoice(queue, first, failure('session_busy')), queue, 'late duplicate cannot touch newer request');
  });
}

for (const result of [failure('invalid_model'), failure('precondition_failed'), failure(null)]) {
  test(`older ${result.code ?? 'unknown-outcome'} failure preserves latest choice but blocks its automatic write`, () => {
    let queue = start(chooseModel(choiceQueue('a', false), choice('first'), true));
    const first = queue.inflight;
    queue = chooseModel(queue, choice('latest', null), false);
    const latest = queue.pending;
    queue = finishChoice(queue, first, result);
    assert.equal(queue.pending, latest);
    assert.match(queue.problem, /previous model change failed.*latest choice is not saved/);
    assert.equal(startChoice(queue), queue);
    queue = observeChoice(observeChoice(queue, 'a', true), 'a', false);
    assert.equal(startChoice(queue), queue);
    assert.equal(start(retryChoice(queue)).inflight, latest);
  });
}

test('newer selection made while busy waits for idle even when older request completes', () => {
  let queue = start(chooseModel(choiceQueue('a', false), choice('first'), true));
  const first = queue.inflight;
  queue = chooseModel(observeChoice(queue, 'a', true), choice('latest'), true);
  queue = finishChoice(queue, first, null);
  assert.equal(startChoice(queue), queue);
  queue = start(observeChoice(queue, 'a', false));
  assert.equal(queue.inflight.choice.model, 'latest');
});

for (const result of [null, failure('session_busy'), failure('precondition_failed')]) {
  test(`session switch discards queued choice visibly and ignores old completion (${result?.code ?? 'success'})`, () => {
    let queue = start(chooseModel(choiceQueue('a', false), choice('old'), true));
    const old = queue.inflight;
    queue = observeChoice(queue, 'b', false);
    assert.equal(queue.pending, null);
    assert.match(queue.problem, /discarded.*session changed/);
    assert.equal(startChoice(queue), queue);
    queue = chooseModel(queue, choice('new'), false);
    const next = queue.pending;
    assert.equal(startChoice(queue), queue, 'old session request still serializes writes');
    queue = finishChoice(queue, old, result);
    assert.equal(queue.pending, next);
    assert.equal(queue.problem, '');
    queue = start(queue);
    assert.equal(queue.inflight.sessionId, 'b');
    assert.equal(queue.inflight.choice.model, 'new');
  });
}

for (const result of [null, failure('precondition_failed'), failure(null)]) {
test(`switching away and back cannot resurrect a discarded choice or old completion (${result?.code ?? 'success/unknown'})`, () => {
  let queue = start(chooseModel(choiceQueue('a', false), choice('old'), true));
  const old = queue.inflight;
  queue = observeChoice(queue, 'b', false);
  queue = observeChoice(queue, 'a', false);
  queue = chooseModel(queue, choice('new'), true);
  const next = queue.pending;
  queue = finishChoice(queue, old, result);
  assert.equal(queue.pending, next);
  assert.equal(queue.problem, '');
  assert.equal(start(queue).inflight.choice.model, 'new');
});
}

test('picker opens without clearing error and keeps escaped error/retry UI', async () => {
  const picker = await readFile(new URL('../src/lib/chat/ModelPicker.svelte', import.meta.url), 'utf8');
  const show = picker.slice(picker.indexOf('  function show()'), picker.indexOf('  $effect(() => {', picker.indexOf('  function show()')));
  assert.doesNotMatch(show, /problem\s*=|problem\]/);
  assert.match(picker, /class="problem" role="alert"/);
  assert.match(picker, /class="error-mark"/);
  assert.match(picker, /class="tip-problem">\{problem\}/);
  assert.match(picker, /onclick=\{retry\}/);
  assert.doesNotMatch(picker, /\{@html/);
});
