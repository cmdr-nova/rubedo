// Focus timing, duplicate mail and missed background transitions are browser-only state.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/attention.ts', import.meta.url), 'utf8'));
const { Attention } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
const session = (id, phase = 'idle', answer = null, blocking_reason = null) => ({
  id, status: { phase, blocking_reason }, activity: { latest_answer: answer && { message_id: answer } },
});
const mail = (mail_id, receiver_session_id = 'parent', kind = 'result') => ({ mail_id, receiver_session_id, sender_session_id: 'child', kind });

test('counts sessions once across turns and mail; focus allows the next completion', () => {
  const attention = new Attention();
  assert.equal(attention.changed(session('a', 'running'), session('a'), true, true), 'finished');
  assert.equal(attention.changed(session('a', 'generating'), session('a'), true, true), null);
  assert.equal(attention.mail(mail('reply', 'a'), true, true), null);
  assert.equal(attention.changed(session('b', 'preparing'), session('b'), true, true), 'finished');
  assert.deepEqual([...attention.unread], ['a', 'b']);
  attention.clear();
  assert.equal(attention.unread.size, 0);
  assert.equal(attention.changed(session('a', 'compacting'), session('a'), true, true), 'finished');
});

test('does not count initial loads, visible changes, unwatched sessions or busy phase changes', () => {
  const attention = new Attention();
  assert.equal(attention.changed(undefined, session('a'), true, true), null);
  assert.equal(attention.changed(session('a', 'running'), session('a'), false, true), null);
  assert.equal(attention.changed(session('a', 'running'), session('a'), true, false), null);
  assert.equal(attention.changed(session('a', 'running'), session('a', 'generating'), true, true), null);
  assert.equal(attention.unread.size, 0);
});

test('a new answer catches a whole turn missed during disconnection, but an idle refresh does not', () => {
  const attention = new Attention();
  assert.equal(attention.changed(session('a', 'idle', 'old'), session('a', 'idle', 'new'), true, true), 'finished');
  attention.clear();
  assert.equal(attention.changed(session('a', 'idle', 'new'), session('a', 'idle', 'new'), true, true), null);
});

test('new blocking reasons need attention without requiring an idle transition', () => {
  const attention = new Attention();
  const blocked = session('a', 'preparing', null, { code: 'quota', detail: 'wait' });
  assert.equal(attention.changed(session('a', 'preparing'), blocked, true, true), 'attention');
  attention.clear();
  assert.equal(attention.changed(blocked, blocked, true, true), null);
});

test('mail marks its watched recipient, ignores tasks and system events, and survives focus deduplication', () => {
  const attention = new Attention();
  for (const kind of ['task', 'webhook', 'event_tool', 'event_turn']) assert.equal(attention.mail(mail(kind, 'parent', kind), true, true), null);
  assert.equal(attention.mail(mail('hidden'), false, true), null);
  assert.equal(attention.mail(mail('visible'), true, false), null);
  assert.equal(attention.mail({ ...mail('system'), sender_session_id: null }, true, true), null);
  assert.equal(attention.mail(mail('reply'), true, true), 'mail');
  assert.deepEqual([...attention.unread], ['parent']);
  attention.clear();
  assert.equal(attention.mail(mail('reply'), true, true), null);
  assert.equal(attention.mail(mail('next'), true, true), 'mail');
});

test('deleted, archived or no-longer-watched sessions can be pruned', () => {
  const attention = new Attention();
  attention.mail(mail('a', 'keep'), true, true);
  attention.mail(mail('b', 'removed'), true, true);
  attention.prune(new Set(['keep']));
  assert.deepEqual([...attention.unread], ['keep']);
});
