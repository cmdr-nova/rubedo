// The font catalogue (font-catalog.ts) reads Bunny Fonts' list and stylesheets,
// and the shipped set (fonts.ts, fonts.css, public/fonts) must agree: every
// family the picker offers has faces, every face has its file and licence, and
// the default code stack starts with Paper Mono everywhere it is written.
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const web = new URL('../../../', import.meta.url);
const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const strip = async (file) =>
  stripTypeScriptTypes(await readFile(new URL(`src/${file}`, web), 'utf8'), {
    mode: 'transform',
  });
const fontsURL = moduleURL(await strip('lib/ui/foundation/fonts.ts'));
const { FONT_FALLBACK, SHIPPED } = await import(fontsURL);
const {
  catalogCssUrl,
  fontsInUse,
  readCatalog,
  readCatalogCss,
  readSources,
  searchCatalog,
} = await import(
  moduleURL(
    (await strip('lib/ui/foundation/font-catalog.ts')).replace(
      "'./fonts'",
      `'${fontsURL}'`,
    ),
  )
);

const LIST = {
  inter: {
    familyName: 'Inter',
    category: 'sans-serif',
    weights: [400],
    styles: ['normal'],
  },
  'fira-code': {
    familyName: 'Fira Code',
    category: 'monospace',
    weights: [300, 400, 500, 600, 700],
    styles: ['normal'],
  },
  'cascadia-code': {
    familyName: 'Cascadia Code',
    category: 'sans-serif',
    weights: [400, 600],
    styles: ['normal', 'italic'],
  },
  lora: {
    familyName: 'Lora',
    category: 'serif',
    weights: [400, 500, 600, 700],
    styles: ['normal', 'italic'],
  },
  'roboto-mono': {
    familyName: 'Roboto Mono',
    category: 'monospace',
    weights: [400],
    styles: ['normal'],
  },
  caveat: {
    familyName: 'Caveat',
    category: 'handwriting',
    weights: [400, 700],
    styles: ['normal'],
  },
  'Bad Id': {
    familyName: 'Bad',
    category: 'serif',
    weights: [400],
    styles: [],
  },
  evil: {
    familyName: 'x";}<style>',
    category: 'serif',
    weights: [400],
    styles: [],
  },
  odd: {
    familyName: 'Odd',
    category: 'gothic',
    weights: 'many',
    styles: 'italic',
  },
};

test('the catalogue leaves out shipped families and malformed entries', () => {
  const families = readCatalog(LIST);
  const names = families.map((entry) => entry.family);
  assert.ok(!names.includes('Inter'), 'Inter ships with albedo');
  assert.ok(!names.includes('Bad') && !names.includes('x";}<style>'));
  assert.deepEqual(
    families.find((entry) => entry.id === 'cascadia-code'),
    {
      id: 'cascadia-code',
      family: 'Cascadia Code',
      category: 'monospace',
      weights: [400, 600],
      italic: true,
    },
  );
  assert.deepEqual(
    families.find((entry) => entry.id === 'odd'),
    {
      id: 'odd',
      family: 'Odd',
      category: 'sans-serif',
      weights: [400],
      italic: false,
    },
  );
  assert.deepEqual(readCatalog(null), []);
  assert.deepEqual(readCatalog('list'), []);
});

test('an empty search lists the popular families of its category', () => {
  const families = readCatalog(LIST);
  assert.deepEqual(
    searchCatalog(families, '', 'monospace').map((entry) => entry.id),
    ['fira-code', 'cascadia-code', 'roboto-mono'],
  );
  assert.deepEqual(
    searchCatalog(families, ' ', undefined).map((entry) => entry.id),
    ['fira-code', 'cascadia-code', 'lora', 'roboto-mono'],
  );
});

test('a search finds only matching families, best match first', async () => {
  const families = readCatalog(LIST);
  assert.deepEqual(
    searchCatalog(families, 'code').map((entry) => entry.family),
    ['Cascadia Code', 'Fira Code'],
  );
  assert.deepEqual(
    searchCatalog(families, 'mono', 'monospace').map((entry) => entry.family),
    ['Roboto Mono'],
  );
  await check(
    fc.property(
      fc.string({ maxLength: 6 }),
      fc.integer({ min: 0, max: 5 }),
      (query, limit) => {
        const found = searchCatalog(families, query, undefined, limit);
        assert.ok(found.length <= limit);
        if (query.trim())
          for (const entry of found)
            assert.ok(
              entry.family.toLowerCase().includes(query.trim().toLowerCase()),
            );
      },
    ),
    200,
  );
});

test("a stylesheet's faces are the kept subsets on fonts.bunny.net", () => {
  const face = (subset, style, weight, url) => `/* ${subset} */
@font-face {
  font-family: 'Lora';
  font-style: ${style};
  font-weight: ${weight};
  src: url(${url}) format('woff2'), url(${url.replace('woff2', 'woff')}) format('woff');
  unicode-range: U+0000-00FF,U+0131;
}`;
  const css = [
    face(
      'latin',
      'normal',
      400,
      'https://fonts.bunny.net/lora/files/lora-latin-400-normal.woff2',
    ),
    face(
      'latin-ext',
      'italic',
      400,
      'https://fonts.bunny.net/lora/files/lora-latin-ext-400-italic.woff2',
    ),
    face(
      'cyrillic',
      'normal',
      400,
      'https://fonts.bunny.net/lora/files/lora-cyrillic-400-normal.woff2',
    ),
    face('latin', 'normal', 600, 'https://elsewhere.example/lora.woff2'),
  ].join('\n\n');
  assert.deepEqual(readCatalogCss(css), [
    {
      subset: 'latin',
      style: 'normal',
      weight: 400,
      unicodeRange: 'U+0000-00FF,U+0131',
      url: 'https://fonts.bunny.net/lora/files/lora-latin-400-normal.woff2',
    },
    {
      subset: 'latin-ext',
      style: 'italic',
      weight: 400,
      unicodeRange: 'U+0000-00FF,U+0131',
      url: 'https://fonts.bunny.net/lora/files/lora-latin-ext-400-italic.woff2',
    },
  ]);
});

test('a family asks for its regular, medium, strong and italic faces', () => {
  const [lora, roboto, caveat] = ['lora', 'roboto-mono', 'caveat'].map((id) =>
    readCatalog(LIST).find((entry) => entry.id === id),
  );
  assert.equal(
    catalogCssUrl(lora),
    'https://fonts.bunny.net/css?family=lora:400,500,600,400i',
  );
  assert.equal(
    catalogCssUrl(lora, true),
    'https://fonts.bunny.net/css?family=lora:400',
  );
  assert.equal(
    catalogCssUrl(roboto),
    'https://fonts.bunny.net/css?family=roboto-mono:400',
  );
  assert.equal(
    catalogCssUrl(caveat),
    'https://fonts.bunny.net/css?family=caveat:400,700',
  );
});

test('preferences keep a catalogue id only for a family a field uses', () => {
  assert.deepEqual(
    readSources(
      { 'Fira Code': 'fira-code', Lora: 'lora', Evil: '../x', Big: 5 },
      ['', 'Fira Code', 'Evil', 'Big'],
    ),
    { 'Fira Code': 'fira-code' },
  );
  assert.deepEqual(readSources('x', ['x']), {});
  assert.deepEqual(
    fontsInUse({
      ui: 'Lora',
      code: 'Fira Code',
      sources: { 'Fira Code': 'fira-code', Caveat: 'caveat' },
    }),
    [{ family: 'Fira Code', id: 'fira-code' }],
  );
  assert.deepEqual(fontsInUse({ ui: '', code: '', sources: { '': 'x' } }), []);
});

test('every shipped family has faces whose files and licences ship', async () => {
  const css = await readFile(
    new URL('src/lib/ui/foundation/fonts.css', web),
    'utf8',
  );
  const faces = [...css.matchAll(/@font-face\s*\{([^}]*)\}/g)].map(
    ([, body]) => ({
      family: /font-family:\s*'([^']+)'/.exec(body)?.[1],
      url: /url\('([^']+)'\)/.exec(body)?.[1],
      swap: /font-display:\s*swap/.test(body),
    }),
  );
  const declared = new Set(faces.map((face) => face.family));
  assert.deepEqual(
    [...declared].sort(),
    SHIPPED.map((entry) => entry.family).sort(),
  );
  for (const face of faces) {
    assert.ok(face.swap, `${face.family} swaps in`);
    assert.match(face.url, /^\/fonts\/[a-z-]+\/[\w.-]+\.woff2$/);
    const file = new URL(`public${face.url}`, web);
    assert.ok(existsSync(file), `${face.url} exists`);
    assert.ok(
      existsSync(new URL('OFL.txt', file)),
      `${face.url} has its licence beside it`,
    );
  }
});

test('the default stacks are the same wherever they are written, code from Paper Mono on', async () => {
  assert.match(FONT_FALLBACK.code, /^'Paper Mono', /);
  const app = await readFile(new URL('src/app.css', web), 'utf8');
  const written = (name) =>
    new RegExp(`\\n\\s*--${name}:\\s*([^;]+);`)
      .exec(app)?.[1]
      .replace(/\s+/g, ' ');
  assert.equal(written('mono'), FONT_FALLBACK.code);
  assert.equal(written('sans'), FONT_FALLBACK.ui);
});
