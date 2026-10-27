// Passages are found again after a re-render, and a chat's notes gather into
// one message in a fixed order; both run in the browser, outside daemon E2E.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

async function load(path, prelude = '') {
  const source = stripTypeScriptTypes((await readFile(new URL(path, import.meta.url), 'utf8')).replace(/^import [\s\S]*?;$/gm, ''));
  return import(`data:text/javascript;base64,${Buffer.from(prelude + source).toString('base64')}`);
}

const quote = await load('../src/lib/quote.ts');
globalThis.__notes = {
  tidy: quote.tidy,
  artifacts: { get: () => ({ title: 'counter', version: 3 }) },
  sessions: { byId: new Map([['s1', { name: 'chat one' }]]) },
  sent: [],
};
const notes = await load(
  '../src/lib/notes.ts',
  'const { tidy, artifacts, sessions } = globalThis.__notes; const uuidv7 = () => "id"; const sendMessage = async (...call) => globalThis.__notes.sent.push(call);',
);

test('a passage is found by its words, the right one of several by its context', () => {
  const text = 'the cat sat. the cat ran. the cat sat again.';
  const second = text.indexOf('the cat', 5);
  const kept = quote.quoteAt(text, second, second + 'the cat'.length);
  assert.equal(kept.quote, 'the cat');
  assert.deepEqual(quote.locate(text, kept), { start: second, end: second + 7 });
  // Drawn again with more before it, the same one is found.
  const redrawn = `intro. ${text}`;
  assert.equal(quote.locate(redrawn, kept).start, second + 'intro. '.length);
});

test('a passage whose words are gone is not found, and an empty one never is', () => {
  assert.equal(quote.locate('nothing like it', { quote: 'the cat', prefix: '', suffix: '' }), null);
  assert.equal(quote.locate('anything', { quote: '', prefix: '', suffix: '' }), null);
});

test('a passage keeps at most its longest, with context either side', () => {
  const text = 'a'.repeat(50) + 'b'.repeat(3000) + 'c'.repeat(50);
  const kept = quote.quoteAt(text, 50, 3050);
  assert.equal(kept.quote.length, quote.LONGEST);
  assert.equal(kept.prefix, 'a'.repeat(quote.CONTEXT));
  assert.equal(kept.suffix, 'b'.repeat(quote.CONTEXT));
});

test('tidy drops blank lines and the space around a passage, keeping indents', () => {
  assert.equal(quote.tidy('  def read(path):  \n\n\n    return 1\n'), 'def read(path):\n    return 1');
});

function board(nodes) {
  return {
    nodes,
    sessionOf: (window) => {
      const node = nodes.find((candidate) => candidate.id === window);
      return node && node.type !== 'note' ? node.data.sessionId : null;
    },
    updateNote(id, data) {
      const node = nodes.find((candidate) => candidate.id === id);
      node.data = { ...node.data, ...data };
    },
  };
}

const note = (id, target, text, extra = {}, y = 0) => ({ id, type: 'note', position: { x: 0, y }, data: { text, target, ...extra } });

test('drafts gather every written, unsent note tied into the session: the chat first, then each window in board order', () => {
  const nodes = [
    { id: 'review:s1', type: 'review', position: { x: 0, y: 0 }, data: { sessionId: 's1' } },
    { id: 'artifact:a', type: 'artifact', position: { x: 0, y: 0 }, data: { sessionId: 's1', artifact: 'a', version: null } },
    { id: 'session:s1', type: 'session', position: { x: 0, y: 0 }, data: { sessionId: 's1' } },
    { id: 'session:s2', type: 'session', position: { x: 0, y: 0 }, data: { sessionId: 's2' } },
    note('n-artifact', { kind: 'element', window: 'artifact:a', selector: 'body > button', version: 2, quote: 'add' }, 'make it bigger'),
    note('n-review-low', { kind: 'lines', window: 'review:s1', path: 'a/b.ts', change: 0, side: 'additions', start: 3, end: 3, quote: '+x' }, 'why', {}, 200),
    note('n-review-high', { kind: 'lines', window: 'review:s1', path: 'a/b.ts', change: 0, side: 'additions', start: 1, end: 1, quote: '+y' }, 'and this', {}, 100),
    note('n-chat', { kind: 'text', window: 'session:s1', entry: 'e1', quote: 'the  cat\n\n sat', prefix: '', suffix: '' }, 'which cat?'),
    note('n-sent', { kind: 'window', window: 'session:s1' }, 'old', { sent: true }),
    note('n-empty', { kind: 'window', window: 'session:s1' }, '   '),
    note('n-other', { kind: 'window', window: 'session:s2' }, 'elsewhere'),
    note('n-loose', undefined, 'loose'),
    note('n-alone', { kind: 'window', window: 'artifact:a' }, 'later', { alone: true }),
  ];
  const ids = notes.drafts(board(nodes), 's1').map((found) => found.id);
  assert.deepEqual(ids, ['n-chat', 'n-review-high', 'n-review-low', 'n-artifact', 'n-alone']);
});

test('one message: what was typed leads, then each note quoting only what it is on', () => {
  const nodes = [
    { id: 'session:s1', type: 'session', position: { x: 0, y: 0 }, data: { sessionId: 's1' } },
    { id: 'artifact:a', type: 'artifact', position: { x: 0, y: 0 }, data: { sessionId: 's1', artifact: 'a', version: null } },
    note('n1', { kind: 'text', window: 'session:s1', entry: 'e1', quote: 'the  cat\n\n sat', prefix: '', suffix: '' }, 'which cat?'),
    note('n2', { kind: 'passage', window: 'artifact:a', selector: 'body > p', version: 2, quote: 'Total: 4', prefix: '', suffix: '' }, 'should be 5'),
  ];
  const text = notes.compose(board(nodes), nodes.slice(2), '  have a look  ');
  assert.equal(text, 'have a look\n\nOn this:\n> the  cat\n>  sat\n\nwhich cat?\n\nOn the artifact “counter” (v2), at `body > p`:\n> Total: 4\n\nshould be 5');
});

test('windowName describes undocked chip windows by their chip and session name', () => {
  const nodes = [
    { id: 'session:s1', type: 'session', position: { x: 0, y: 0 }, data: { sessionId: 's1' } },
    { id: 'chip:session:s1:model', type: 'chip', position: { x: 0, y: 0 }, data: { sessionId: 's1', chip: 'model', parent: 'session:s1' } },
    { id: 'chip:session:s1:jobs', type: 'chip', position: { x: 0, y: 0 }, data: { sessionId: 's1', chip: 'jobs', parent: 'session:s1' } },
  ];
  assert.equal(notes.windowName(board(nodes), 'chip:session:s1:model'), 'the context of chat one');
  assert.equal(notes.windowName(board(nodes), 'chip:session:s1:jobs'), 'the jobs of chat one');
});

test('sending all notes sends one message per session and skips the ones kept alone', async () => {
  const nodes = [
    { id: 'session:s1', type: 'session', position: { x: 0, y: 0 }, data: { sessionId: 's1' } },
    { id: 'session:s2', type: 'session', position: { x: 0, y: 0 }, data: { sessionId: 's2' } },
    note('a', { kind: 'window', window: 'session:s1' }, 'one'),
    note('b', { kind: 'window', window: 'session:s1' }, 'two', {}, 10),
    note('c', { kind: 'window', window: 'session:s2' }, 'three'),
    note('d', { kind: 'window', window: 'session:s2' }, 'not yet', { alone: true }),
  ];
  globalThis.__notes.sent = [];
  await notes.sendAllNotes(board(nodes));
  assert.deepEqual(globalThis.__notes.sent.map(([session, , text]) => [session, text]), [
    ['s1', 'one\n\ntwo'],
    ['s2', 'three'],
  ]);
  assert.deepEqual(nodes.slice(2).map((found) => !!found.data.sent), [true, true, true, false]);
});
