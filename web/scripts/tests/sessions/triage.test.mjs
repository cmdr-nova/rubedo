// The phone's list puts first the chats that wait on you (triage.ts). A
// mistake there hides a question you were meant to answer, or nags about one
// you already did, so check the rules on generated session summaries: what
// counts as asking, which need wins, and that sorting the list loses and
// repeats nothing.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/sessions/triage.ts', import.meta.url),
    'utf8',
  ),
);
const { asks, lastWords, needOf, triage, doing, STALE_MS } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const NOW = Date.parse('2026-11-24T12:00:00Z');
const PHASES = ['idle', 'preparing', 'generating', 'running', 'compacting'];
const KINDS = ['assistant', 'thinking', 'tool', 'input', 'note', 'error'];
const CLOSERS = [' ', ')', ']', '"', "'", '`', '*', '_', '~', '»', '”', '’'];

const prose = fc
  .string({ maxLength: 40 })
  .map((text) => text.replace(/[?？]/g, '.'));
const closers = fc
  .array(fc.constantFrom(...CLOSERS), { maxLength: 4 })
  .map((chars) => chars.join(''));
const line = fc.record({
  kind: fc.constantFrom(...KINDS),
  text: fc.oneof(
    prose,
    prose.map((text) => `${text}?`),
  ),
});

let serial = 0;
const session = fc
  .record({
    phase: fc.constantFrom(...PHASES),
    blocked: fc.option(
      fc.record({
        code: fc.constantFrom('provider_sign_in', 'refused'),
        detail: prose,
      }),
      { nil: null },
    ),
    moved: fc.boolean(),
    answered: fc.boolean(),
    ago: fc.integer({ min: 0, max: 2 * STALE_MS }),
    lines: fc.array(line, { maxLength: 6 }),
  })
  .map(({ phase, blocked, moved, answered, ago, lines }) => ({
    id: `s${serial++}`,
    moved,
    activity_at: new Date(NOW - ago).toISOString(),
    status: { phase, blocking_reason: blocked },
    preferences: { pinned: false, archived: false, opens: 0 },
    current_progress: [],
    activity: {
      lines,
      latest_progress: null,
      latest_answer: answered ? { message_id: 'm', bytes: 1 } : null,
    },
  }));

test('an answer asks when its last line ends in a question mark', () => {
  check(
    fc.property(prose, prose, closers, (before, last, tail) => {
      assert.equal(asks(`${before}\n${last}?${tail}`), true);
      assert.equal(asks(`${before}\n${last}？`), true);
      // Prose after the question means the agent went on past it.
      if (/\S/.test(last)) assert.equal(asks(`${before}?\n${last}`), false);
      assert.equal(asks(`${before}\n${last}${tail}`), false);
    }),
  );
});

test('the last words are the trailing run of the agent’s own lines', () => {
  const at = (kind, text) => ({ kind, text });
  const words = (lines) => lastWords({ activity: { lines } });
  assert.equal(
    words([
      at('assistant', 'old'),
      at('tool', 'ran'),
      at('assistant', ' a '),
      at('assistant', 'b?'),
    ]),
    'a\nb?',
  );
  // An empty trailing line of another kind does not cut the run short.
  assert.equal(words([at('assistant', 'done?'), at('tool', '  ')]), 'done?');
  assert.equal(words([at('assistant', 'done?'), at('tool', 'ran')]), '');
  assert.equal(words([]), '');
  assert.equal(lastWords({}), '');
});

test('a block waits on you first, and nothing else waits while a chat works', () => {
  check(
    fc.property(session, fc.boolean(), (summary, unread) => {
      const need = needOf(summary, unread, NOW);
      const blocked = summary.status.blocking_reason;
      if (blocked) {
        assert.deepEqual(need, {
          kind: 'blocked',
          text: blocked.detail || blocked.code,
        });
        return;
      }
      if (summary.status.phase !== 'idle' || summary.moved) {
        assert.equal(need, null);
        return;
      }
      const words = lastWords(summary);
      const fresh = NOW - Date.parse(summary.activity_at) < STALE_MS;
      if (summary.activity.latest_answer && asks(words) && fresh)
        assert.deepEqual(need, { kind: 'question', text: words });
      else if (unread) assert.deepEqual(need, { kind: 'reply', text: words });
      else assert.equal(need, null);
    }),
    300,
  );
});

test('triage sorts every chat into exactly one group', () => {
  check(
    fc.property(
      fc.array(session, { maxLength: 12 }),
      fc.func(fc.boolean()),
      (sessions, picked) => {
        const unread = new Set(
          sessions.filter((s) => picked(s.id)).map((s) => s.id),
        );
        const { needs, working, rest } = triage(sessions, unread, NOW);
        const seen = [
          ...needs.map(({ session }) => session),
          ...working,
          ...rest,
        ];
        assert.equal(seen.length, sessions.length);
        assert.deepEqual(new Set(seen), new Set(sessions));
        for (const { session, need } of needs)
          assert.deepEqual(need, needOf(session, unread.has(session.id), NOW));
        for (const s of working) {
          assert.equal(needOf(s, unread.has(s.id), NOW), null);
          assert.notEqual(s.status.phase, 'idle');
        }
        for (const s of rest) {
          assert.equal(needOf(s, unread.has(s.id), NOW), null);
          assert.equal(s.status.phase, 'idle');
        }
        // The rest keep the list's own order; the others go newest first.
        assert.deepEqual(
          rest,
          sessions.filter((s) => rest.includes(s)),
        );
        const times = (list) => list.map((s) => Date.parse(s.activity_at));
        for (const list of [needs.map(({ session }) => session), working]) {
          const at = times(list);
          assert.deepEqual(
            at,
            [...at].sort((a, b) => b - a),
          );
        }
      },
    ),
    200,
  );
});

test('a working chat shows its newest progress, else its last line', () => {
  const base = {
    activity: {
      lines: [
        { kind: 'tool', text: ' ran tests ' },
        { kind: 'note', text: ' ' },
      ],
    },
  };
  assert.equal(doing(base), 'ran tests');
  assert.equal(
    doing({
      ...base,
      activity: { ...base.activity, latest_progress: 'building' },
    }),
    'building',
  );
  assert.equal(
    doing({
      ...base,
      current_progress: [{ title: 'first' }, { title: 'second' }],
    }),
    'second',
  );
  assert.equal(doing({}), '');
});
