// index.html's startup script writes the saved font stacks before the
// workspace loads, so the pairing screens use them. It has its own copy of
// fonts.ts's fontStack, and the two must write the same stacks.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from './property.mjs';

const source = stripTypeScriptTypes(
  await readFile(new URL('../src/lib/fonts.ts', import.meta.url), 'utf8'),
);
const { FONT_FALLBACK, fontStack } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);
const page = await readFile(new URL('../index.html', import.meta.url), 'utf8');
const startup = new Function(
  'document',
  'localStorage',
  'matchMedia',
  /<script>([\s\S]*?)<\/script>/.exec(page)[1],
);

// The custom properties the startup script sets for these saved preferences.
function applied(prefs) {
  const properties = new Map();
  const storage = new Map([['albedo.prefs.v4', JSON.stringify(prefs)]]);
  startup(
    {
      cookie: '',
      documentElement: {
        dataset: {},
        style: { setProperty: (name, value) => properties.set(name, value) },
      },
    },
    { getItem: (key) => storage.get(key) ?? null },
    () => ({ matches: false }),
  );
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

test('startup writes the same font stacks as the workspace', () => {
  check(
    fc.property(families, families, fc.boolean(), (ui, code, dark) => {
      const properties = applied({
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
    }),
    300,
  );
});
