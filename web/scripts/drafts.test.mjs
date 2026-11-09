// A draft outlives its composer, and a reload: written to storage once typing
// pauses, read back by the next page, dropped when emptied. Pending attachment
// reads must also outlive composer unmount/remount, which daemon E2E cannot reach.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

async function load(path, prelude = '') {
  const source = stripTypeScriptTypes(
    (await readFile(new URL(path, import.meta.url), 'utf8')).replace(
      /^import [\s\S]*?;$/gm,
      '',
    ),
  );
  return import(
    `data:text/javascript;base64,${Buffer.from(prelude + source).toString('base64')}`
  );
}

const store = new Map();
globalThis.localStorage = {
  getItem: (key) => store.get(key) ?? null,
  setItem: (key, value) => store.set(key, String(value)),
  removeItem: (key) => store.delete(key),
};
const { withoutMarkers, remapMarkers } = await load(
  '../src/lib/chat/attachments.ts',
);
globalThis.__drafts = { withoutMarkers, remapMarkers };

// Each call is a page load: a module of its own, with the same storage.
let pages = 0;
const page = () =>
  load(
    '../src/lib/chat/drafts.ts',
    `const SvelteMap = Map; const { withoutMarkers, remapMarkers } = globalThis.__drafts; /* page ${++pages} */\n`,
  );
const paused = () => new Promise((resolve) => setTimeout(resolve, 400));

test('a draft is saved once typing pauses and the next page starts with it', async () => {
  const { draftOf } = await page();
  const draft = draftOf('s1');
  assert.equal(draft.text, '');
  draft.text = 'half a thought';
  assert.equal(store.size, 0, 'nothing is written on every keystroke');
  await paused();
  const next = (await page()).draftOf('s1');
  assert.equal(next.text, 'half a thought');
  assert.equal(
    (await page()).draftOf('s2').text,
    '',
    'another session has its own',
  );
});

test('a draft keeps its words and loses the markers of images that do not survive a reload', async () => {
  const { draftOf } = await page();
  draftOf('s3').text = 'look at [Image #1] and also [Image #2], then fix it';
  await paused();
  assert.equal(
    (await page()).draftOf('s3').text,
    'look at and also, then fix it',
  );
});

test('an emptied or sent draft leaves nothing behind', async () => {
  const { draftOf } = await page();
  const draft = draftOf('s4');
  draft.text = 'to be sent';
  await paused();
  assert.ok(store.has('albedo.draft.v1:s4'));
  draft.text = '';
  await paused();
  assert.equal(store.has('albedo.draft.v1:s4'), false);
  assert.equal((await page()).draftOf('s4').text, '');
});

test('cancelled mixed inputs restore after newer edits without colliding or losing bytes', async () => {
  const { draftOf } = await page();
  const draft = draftOf('cancelled-mixed');
  const active = { name: 'new.txt', data: 'bmV3', size: 3 };
  const image = {
    mime_type: 'image/png',
    data: 'AA==',
    preview: 'data:image/png;base64,AA==',
  };
  const file = { name: 'old.txt', data: 'AP8=', size: 2 };
  draft.files.set(7, active);
  draft.next = 7;
  draft.text = 'newer thought';
  const shown = [];
  draft.show = (text) => shown.push(text);
  draft.restore([
    {
      text: 'first [Image #1] [File #1: old.txt] again [File #1: old.txt]',
      images: [image],
      files: [file],
    },
    { text: 'second [File #1: old.txt]', images: [], files: [file] },
  ]);
  assert.equal(draft.text, 'newer thought\n\nfirst [Image #8] again\n\nsecond');
  assert.equal(draft.files.get(7), active);
  assert.equal(draft.images.get(8), image);
  assert.equal(draft.files.get(9), file);
  assert.equal(draft.files.get(10).data, 'AP8=');
  assert.deepEqual(
    shown,
    [draft.text],
    'upstream restore displays the complete draft',
  );
  draft.save();
  assert.equal(
    (await page()).draftOf('cancelled-mixed').text,
    'newer thought\n\nfirst again\n\nsecond',
    'reload keeps prose without dangling markers',
  );
});

test('attachment reads, messages and errors follow a draft across composer replacements', async () => {
  const { draftOf } = await page();
  const draft = draftOf('reading-files');
  draft.text = 'first thought';
  let release;
  const gate = new Promise((resolve) => {
    release = resolve;
  });
  const events = [];
  const old = [];
  const unsubscribe = draft.subscribe(() => old.push(draft.text));
  const reading = draft.readAttachments(async () => {
    events.push('first read');
    await gate;
    draft.files.set(1, { name: 'notes.txt', data: 'YQ==', size: 1 });
  });
  const failed = draft.readAttachments(async () => {
    events.push('second read');
    draft.notice = "couldn't read the other file";
  });
  assert.equal(draft.reading, 2);
  unsubscribe();
  const oldCount = old.length;
  const replacement = draftOf('reading-files');
  const seen = [];
  const leave = replacement.subscribe(() =>
    seen.push({
      text: replacement.text,
      reading: replacement.reading,
      notice: replacement.notice,
    }),
  );
  replacement.text = 'edited after returning';
  await Promise.resolve();
  assert.deepEqual(events, ['first read']);
  release();
  await Promise.all([reading, failed]);
  assert.deepEqual(events, ['first read', 'second read']);
  assert.equal(replacement.text, 'edited after returning');
  assert.equal(replacement.files.get(1).size, 1);
  assert.equal(replacement.reading, 0);
  assert.deepEqual(seen.at(-1), {
    text: replacement.text,
    reading: 0,
    notice: "couldn't read the other file",
  });
  assert.equal(
    old.length,
    oldCount,
    'the destroyed composer no longer receives updates',
  );
  leave();
});
