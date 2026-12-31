// What a browser saved before keeps its meaning when a default changes. Runs the
// real preferences module on stored values and reads back what it saves.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compileModule } from 'svelte/compiler';
import { flushSync } from 'svelte';

const KEY = 'albedo.prefs.v4';
const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const stubs = {
  './foundation/font-store': 'export const restoreFonts = async () => {};',
};

async function load(url) {
  const source = await readFile(url, 'utf8');
  let code = stripTypeScriptTypes(source, { mode: 'transform' });
  if (url.pathname.endsWith('.svelte.ts'))
    code = compileModule(code, { filename: 'module.svelte.js' }).js.code;
  for (const [whole, , path] of [
    ...code.matchAll(/(?:from|import) (['"])(.*?)\1/g),
  ]) {
    let target;
    if (stubs[path]) target = moduleURL(stubs[path]);
    else if (path.startsWith('.')) target = await load(await file(path, url));
    else target = import.meta.resolve(path);
    code = code.replace(
      whole,
      whole.replace(path, () => target),
    );
  }
  return moduleURL(code);
}
async function file(path, from) {
  for (const suffix of ['.ts', '.svelte.ts', '']) {
    const url = new URL(path + suffix, from);
    if (await readFile(url).catch(() => null)) return url;
  }
  throw new Error(`cannot resolve ${path}`);
}

const prefsURL = await load(
  new URL('../../../src/lib/ui/prefs.svelte.ts', import.meta.url),
);
const prefsCode = Buffer.from(prefsURL.split(',')[1], 'base64').toString();
let runs = 0;
/** The preferences a browser opens with, and what it has saved since. */
async function open(saved) {
  const storage = new Map(saved ? [[KEY, JSON.stringify(saved)]] : []);
  globalThis.document = {
    cookie: '',
    documentElement: {
      dataset: {},
      style: { setProperty() {}, removeProperty() {} },
    },
  };
  globalThis.localStorage = {
    getItem: (key) => storage.get(key) ?? null,
    setItem: (key, value) => storage.set(key, value),
    removeItem: (key) => storage.delete(key),
  };
  globalThis.matchMedia = () => ({ matches: false, addEventListener() {} });
  const { prefs } = await import(moduleURL(`${prefsCode}\n// ${runs++}`));
  return {
    prefs,
    saved: () => {
      flushSync();
      return JSON.parse(storage.get(KEY));
    },
  };
}

test('traces start collapsed, also where the old default was saved', async () => {
  assert.equal((await open()).prefs.collapseTraces, true);
  const earlier = await open({ theme: 'dark', collapseTraces: false });
  assert.equal(earlier.prefs.collapseTraces, true);
  assert.equal(earlier.prefs.theme, 'dark');
});

test('traces opened by choice stay open', async () => {
  const first = await open();
  first.prefs.collapseTraces = false;
  const again = await open(first.saved());
  assert.equal(again.prefs.collapseTraces, false);
  again.prefs.collapseTraces = true;
  assert.equal((await open(again.saved())).prefs.collapseTraces, true);
});
