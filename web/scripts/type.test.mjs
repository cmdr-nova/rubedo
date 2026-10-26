// The text scales, where the settings pane's sliders meet app.css: the canvas follows
// the chrome's size until it takes one of its own, and every number that arrives is a
// whole px inside the sliders' range. The ratios are what <html> carries.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

async function load(path) {
  const source = stripTypeScriptTypes((await readFile(new URL(path, import.meta.url), 'utf8')).replace(/^import [\s\S]*?;$/gm, ''));
  return import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
}

const { BASE_SIZE, SIZE_MAX, SIZE_MIN, TEXT_DEFAULTS, readText, textScales } = await load('../src/lib/type.ts');

test('the default sizes are the client\'s base: every scale is one', () => {
  assert.deepEqual(TEXT_DEFAULTS, { ui: BASE_SIZE, canvas: BASE_SIZE, own: false });
  assert.equal(textScales(TEXT_DEFAULTS)['--ui-scale'], '1');
  assert.equal(textScales(TEXT_DEFAULTS)['--canvas-scale'], '1');
});

test('the canvas follows the chrome\'s size until it takes one of its own', () => {
  // One slider moves the chat too, because the canvas ground is em's origin: off means it reads --ui-scale.
  const follows = textScales({ ui: 16, canvas: BASE_SIZE, own: false });
  assert.equal(follows['--ui-scale'], String(16 / BASE_SIZE));
  assert.equal(follows['--canvas-scale'], String(16 / BASE_SIZE));

  // On, the canvas has its own size, and the chrome's does not move it.
  const own = textScales({ ui: 10, canvas: 20, own: true });
  assert.equal(own['--ui-scale'], String(10 / BASE_SIZE));
  assert.equal(own['--canvas-scale'], String(20 / BASE_SIZE));

  // The canvas's number is only read when it has a size of its own.
  assert.deepEqual(textScales({ ui: 18, canvas: 999, own: false }), textScales({ ui: 18, canvas: BASE_SIZE, own: false }));
});

test('a saved number is whole, inside the sliders\' range, and never from untrusted JSON', () => {
  assert.deepEqual(readText(undefined), TEXT_DEFAULTS);
  assert.deepEqual(readText(null), TEXT_DEFAULTS);
  assert.deepEqual(readText('16'), TEXT_DEFAULTS);
  assert.deepEqual(readText({ ui: '16' }), TEXT_DEFAULTS);

  // Past either end of the sliders, and back inside it.
  assert.equal(readText({ ui: 40 }).ui, SIZE_MAX);
  assert.equal(readText({ canvas: 40, own: true }).canvas, SIZE_MAX);
  assert.equal(readText({ ui: -20 }).ui, SIZE_MIN);
  assert.equal(readText({ canvas: -20, own: true }).canvas, SIZE_MIN);

  // A decimal becomes the whole px the slider can send.
  assert.equal(readText({ ui: 16.4 }).ui, 16);
  assert.equal(readText({ ui: 16.7 }).ui, 17);

  // Nothing that is not a finite number at all.
  assert.deepEqual(readText({ ui: Number.NaN, canvas: Number.POSITIVE_INFINITY }), TEXT_DEFAULTS);

  // own is a switch, read only as true: everything else keeps the canvas with the chrome.
  assert.equal(readText({}).own, false);
  assert.equal(readText({ own: true }).own, true);
  assert.equal(readText({ own: 'true' }).own, false);

  // A round trip through JSON keeps the same scales.
  const saved = { ui: 18, canvas: 11, own: true };
  assert.deepEqual(textScales(readText(JSON.parse(JSON.stringify(saved)))), textScales(saved));
});
