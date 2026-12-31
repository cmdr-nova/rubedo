// How a finished turn's steps become the bars in its foot.
import assert from 'node:assert/strict';
import test from 'node:test';
import { barsOf } from '../../../src/lib/transcript/thread/bars.ts';

const stamp = (seconds) => new Date(seconds * 1000).toISOString();
const call = (from, to, trace, failed = false) => ({
  kind: 'tool',
  failed,
  trace: trace && { changes: [], activities: [], ...trace },
  entry: { created_at: stamp(to), tool: { started_at: stamp(from) } },
});
const thought = (seconds) => ({ kind: 'thinking', ms: seconds * 1000 });
const bars = (steps, end) =>
  barsOf(steps, end * 1000, (step) => step.failed).map(({ kind, ms }) => [
    kind,
    ms / 1000,
  ]);
const read = { activities: [{ kind: 'read' }] };

test('each step is a bar as long as it took, and the rest is the reply', () => {
  const edit = { ...read, changes: [{ path: 'a.ts' }] };
  assert.deepEqual(
    bars(
      [
        thought(10),
        call(110, 115, read),
        { kind: 'user' },
        call(115, 135, edit),
        call(135, 140, undefined, true),
        thought(4),
      ],
      150,
    ),
    [
      ['thinking', 10],
      ['looking', 5],
      ['working', 20],
      ['failed', 5],
      ['thinking', 4],
      ['writing', 6],
    ],
  );
});

test('short steps share a bar, and a failed one keeps its own', () => {
  const quick = Array.from({ length: 300 }, (_, i) =>
    call(100 + i, 101 + i, i % 3 ? undefined : read, i === 150),
  );
  const made = bars(quick, 400);
  assert.ok(made.length <= 52, `${made.length} bars`);
  assert.deepEqual(
    made.filter(([kind]) => kind === 'failed'),
    [['failed', 1]],
  );
  assert.equal(
    made.reduce((sum, [, seconds]) => sum + seconds, 0),
    300,
  );
});

test('steps with no times still get a bar each, and no reply is guessed', () => {
  const untimed = { kind: 'tool', entry: { tool: {} } };
  assert.deepEqual(bars([{ kind: 'thinking', ms: null }, untimed], 10), [
    ['thinking', 0],
    ['working', 0],
  ]);
});
