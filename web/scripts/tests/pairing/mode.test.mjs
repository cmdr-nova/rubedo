// `albedo web` marks the page it serves. Without the mark the same files
// show the pairing gate, so a wrong reading puts every user on the wrong
// screen.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/pairing/mode.ts', import.meta.url),
    'utf8',
  ),
);
let copy = 0;
// Each import gets its own URL, so the module evaluates again.
const mode = async () =>
  (
    await import(
      `data:text/javascript;base64,${Buffer.from(`${source}\n// ${copy++}`).toString('base64')}`
    )
  ).paired;

test('a page is paired-mode only when a document lacks the gateway mark', async (t) => {
  t.after(() => delete globalThis.document);
  const page = (html) => ({
    // The selector the page uses, answered from the served markup.
    querySelector: (selector) =>
      /meta\[name="albedo-gateway"\]/.test(selector) &&
      /<meta name="albedo-gateway"/.test(html)
        ? {}
        : null,
  });
  delete globalThis.document;
  assert.equal(await mode(), false, 'no document, as in these tests');
  globalThis.document = page('<head><meta charset="utf-8" /></head>');
  assert.equal(await mode(), true, 'a static host');
  globalThis.document = page(
    '<head><meta name="albedo-gateway" content="1" /></head>',
  );
  assert.equal(await mode(), false, 'served by albedo web');
});
