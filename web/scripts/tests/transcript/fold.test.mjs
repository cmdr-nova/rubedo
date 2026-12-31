// Which rows a turn leaves in the thread with traces collapsed. The rules run on
// blocks alone; transcript.test.mjs checks them on history.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = new URL('../../../src/lib/', import.meta.url);
const moduleURL = async (path, fix = (code) => code) =>
  `data:text/javascript;base64,${Buffer.from(
    fix(stripTypeScriptTypes(await readFile(new URL(path, source), 'utf8'))),
  ).toString('base64')}`;
const jobNote = await moduleURL('runtime/job-note.ts');
const { foldTurns } = await import(
  await moduleURL('transcript/thread/fold.ts', (code) =>
    code.replace("'../../runtime/job-note'", JSON.stringify(jobNote)),
  )
);

const said = (key, plate = false) => ({ kind: 'assistant', key, plate });
const asked = (key) => ({ kind: 'user', key });
const letter = (key) => ({ kind: 'user', key, mail: {} });
const did = (key, shows = false) => ({ kind: 'tool', key, shows });
const end = (key, { text = '', files = 0, tools = 1 } = {}) => ({
  kind: 'end',
  key,
  text,
  tools,
  elapsedMs: 1000,
  changed: { files, added: 0, removed: 0 },
});
const fold = (blocks, open = false) =>
  foldTurns(blocks, {
    letter: (block) => !!block.mail,
    shows: (step) => !!step.shows,
    open,
  });
const keys = (list) => list.map((item) => item.key);

test('a silent turn gives its steps to the one that follows it', () => {
  const silent = [asked('q'), did('a'), end('1'), letter('m'), did('b')];
  // The last one still signs off, or its work would show nowhere.
  const [, last] = fold([...silent, end('2')]).groups;
  assert.deepEqual(
    [last.key, last.tools, last.elapsedMs, keys(last.steps)],
    ['2', 2, 2000, ['a', 'm', 'b']],
  );
  const { groups } = fold([
    ...silent,
    end('2'),
    letter('n'),
    said('r'),
    end('3', { text: 'all in' }),
  ]);
  assert.deepEqual(keys(groups), ['q', 'r', '3']);
  assert.deepEqual(keys(groups[2].steps), ['a', 'm', 'b', 'n']);
});

test('a silent turn keeps its sign-off before your own message, or when it changed files', () => {
  const next = [said('r'), end('2', { text: 'done' })];
  assert.deepEqual(
    keys(fold([did('a'), end('1'), asked('q'), ...next]).groups),
    ['1', 'q', 'r', '2'],
  );
  assert.deepEqual(
    keys(fold([did('a'), end('1', { files: 1 }), letter('m'), ...next]).groups),
    ['1', 'r', '2'],
  );
});

test('what a step made shows where it was made, and the step still folds', () => {
  const { groups } = fold([
    asked('q'),
    did('a', true),
    did('b'),
    did('c', true),
    said('r'),
    end('1', { text: 'two pictures' }),
  ]);
  assert.deepEqual(keys(groups), ['q', 'output:a', 'r', '1']);
  assert.deepEqual(keys(groups[1].steps), ['a', 'c']);
  assert.deepEqual(keys(groups[3].steps), ['a', 'b', 'c']);
});

test('sessions a turn started fold with it; one started between turns does not', () => {
  const started = (key) => ({ kind: 'started', key, ids: [key] });
  const { groups } = fold([
    did('a'),
    started('agent'),
    said('r'),
    end('1', { text: 'going' }),
    started('clicked'),
  ]);
  assert.deepEqual(keys(groups), ['r', '1', 'clicked']);
  assert.deepEqual(keys(groups[1].steps), ['a', 'agent']);
});

test('a running turn holds its steps, and one that stopped unsigned shows them as work', () => {
  const thought = { kind: 'thinking', key: 't' };
  const blocks = [asked('q'), thought, asked('pending')];
  const running = fold(blocks, true);
  assert.deepEqual(keys(running.groups), ['q', 'pending']);
  assert.deepEqual(running.steps, [thought]);
  const stopped = fold(blocks);
  assert.deepEqual(keys(stopped.groups), ['q', 'work:from:t', 'pending']);
  assert.deepEqual(stopped.steps, []);
});
