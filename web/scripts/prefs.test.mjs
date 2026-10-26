// Browser-only palette migration and first-paint CSS cannot be exercised through the daemon API.
// Catch saved/imported colours being dropped, unsafe values reaching CSS, or reload flashing defaults.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import vm from 'node:vm';

// The pure readers share the preferences module; do not instantiate its browser/Svelte singleton.
const source = stripTypeScriptTypes((await readFile(new URL('../src/lib/prefs.svelte.ts', import.meta.url), 'utf8'))
  .replace(/^import .*;$/gm, '')
  .replace(/^export const prefs = new Prefs\(\);$/m, ''));
const { DEFAULTS, readPalette, seedVariables } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
const html = await readFile(new URL('../index.html', import.meta.url), 'utf8');
const startup = html.match(/<script>([\s\S]*?)<\/script>/)[1];

function firstPaint(saved) {
  const styles = new Map();
  vm.runInNewContext(startup, {
    document: { cookie: '', documentElement: { dataset: {}, style: { setProperty: (name, value) => styles.set(name, value) } } },
    localStorage: { getItem: () => JSON.stringify(saved) },
    matchMedia: () => ({ matches: false }),
  });
  return styles;
}

test('old palettes retain their seeds and gain semantic defaults independently in each mode', () => {
  const old = { accent: '#00acce', background: '#101416', foreground: '#c7cbce', contrast: 100 };
  for (const mode of ['light', 'dark']) {
    const palette = readPalette(old, mode);
    for (const key of Object.keys(old)) assert.equal(palette[key], old[key]);
    assert.equal(palette.added, DEFAULTS[mode].added);
    assert.equal(palette.danger, DEFAULTS[mode].danger);
    assert.equal(palette.you, null);
  }
});

test('only complete hex colours reach semantic CSS; a cleared speaker override returns to automatic', () => {
  for (const invalid of [null, false, {}, 123456, '#abc', 'red', '#12gg45', '#123456; color:red']) {
    const palette = readPalette({ added: invalid, danger: invalid, you: invalid }, 'dark');
    assert.equal(palette.added, DEFAULTS.dark.added);
    assert.equal(palette.danger, DEFAULTS.dark.danger);
    assert.equal(seedVariables(palette)['--you'], '');
    const startup = firstPaint({ theme: 'dark', palettes: { dark: { added: invalid, danger: invalid, you: invalid } } });
    for (const name of ['--added', '--danger', '--you']) assert.equal(startup.has(name), false);
  }
});

test('custom semantic colours agree before first paint and after preferences load in either mode', () => {
  const palettes = {
    light: { ...DEFAULTS.light, added: '#00753A', danger: '#AC413A', you: '#006283' },
    dark: { ...DEFAULTS.dark, added: '#4DB073', danger: '#EC7D71', you: '#00ACCE' },
  };
  for (const mode of ['light', 'dark']) {
    const loaded = seedVariables(readPalette(palettes[mode], mode));
    const startup = firstPaint({ theme: mode, palettes });
    for (const name of ['--added', '--danger', '--you']) assert.equal(startup.get(name).toLowerCase(), loaded[name]);
    const other = mode === 'light' ? 'dark' : 'light';
    assert.notEqual(loaded['--danger'], palettes[other].danger.toLowerCase());
  }
});
