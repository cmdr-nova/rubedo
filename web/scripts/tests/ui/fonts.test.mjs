// The first-paint script (src/first-paint.ts) writes the saved font stacks
// before the workspace loads, so the pairing screens use them. It must write
// the stacks prefs.svelte.ts writes from the same saved fields.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const strip = async (file) =>
  stripTypeScriptTypes(
    await readFile(new URL(`../../../src/${file}`, import.meta.url), 'utf8'),
    { mode: 'transform' },
  );
const fontsURL = moduleURL(await strip('lib/ui/foundation/fonts.ts'));
const { FONT_FALLBACK, fontStack } = await import(fontsURL);
const startup = (await strip('first-paint.ts'))
  .replace("'./lib/ui/foundation/fonts'", `'${fontsURL}'`)
  .replace(
    "'./lib/ui/foundation/type'",
    `'${moduleURL(await strip('lib/ui/foundation/type.ts'))}'`,
  )
  .replace(
    "'./lib/ui/foundation/theme'",
    `'${moduleURL(await strip('lib/ui/foundation/theme.ts'))}'`,
  );

// The custom properties the startup script sets for these saved preferences.
let runs = 0;
async function applied(prefs) {
  const properties = new Map();
  const storage = new Map([['albedo.prefs.v4', JSON.stringify(prefs)]]);
  globalThis.document = {
    cookie: '',
    documentElement: {
      dataset: {},
      style: { setProperty: (name, value) => properties.set(name, value) },
    },
  };
  globalThis.localStorage = { getItem: (key) => storage.get(key) ?? null };
  globalThis.matchMedia = () => ({ matches: false });
  // Each run is a module of its own, so it runs again.
  await import(moduleURL(`${startup}\n// ${runs++}`));
  return properties;
}

// What prefs.svelte.ts writes for a saved field: text up to 200 characters,
// and nothing for any other value.
function expected(value, fallback) {
  return fontStack(
    typeof value === 'string' ? value.slice(0, 200) : '',
    fallback,
  );
}

const families = fc.oneof(
  fc.string({ maxLength: 260 }),
  fc
    .array(
      fc.oneof(
        fc.constantFrom(
          'serif',
          'Sans-Serif',
          'monospace',
          'cursive',
          'fantasy',
          'system-ui',
          'ui-serif',
          'UI-sans-serif',
          'ui-monospace',
          'ui-rounded',
          'math',
          'emoji',
          '"Iosevka"',
          "'A'",
          'x;y{z}<w>\\v',
        ),
        fc.string({ maxLength: 20 }),
      ),
      { maxLength: 6 },
    )
    .map((names) => names.join(', ')),
  fc.constantFrom(undefined, null, 12, ['Inter']),
);

test('startup writes the same font stacks as the workspace', async () => {
  await check(
    fc.asyncProperty(
      families,
      families,
      fc.boolean(),
      async (ui, code, dark) => {
        const properties = await applied({
          theme: dark ? 'dark' : 'light',
          fonts: { ui, code },
        });
        assert.equal(
          properties.get('--sans') ?? null,
          expected(ui, FONT_FALLBACK.ui),
        );
        assert.equal(
          properties.get('--mono') ?? null,
          expected(code, FONT_FALLBACK.code),
        );
      },
    ),
    300,
  );
});
