// The design guide's accessibility notes are the spec for the parts it shows.
// Render the real components on the server and check that the markup carries
// what the notes promise to a screen reader: the roles, names and native
// controls. Keys and focus are browser behaviour; these check the tree.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { compile } from 'svelte/compiler';
import { render } from 'svelte/server';

const moduleURL = (code) =>
  `data:text/javascript;base64,${Buffer.from(code).toString('base64')}`;
const source = new URL('../../../src/lib/', import.meta.url);

// Modules that read the page or the clock at import, replaced by still ones.
const stubs = new Map([
  [
    'transcript/live.svelte.ts',
    `export const clock = { tick: 0, use() {} };
     export const motion = { reduced: false };
     export const liveMood = () => 'working';
     export const liveFrames = () => ['(・ω・)', '(・ω・)ﾉ'];`,
  ],
  ['ui/prefs.svelte.ts', 'export const prefs = { animateFaces: true };'],
  ['ui/markdown.ts', 'export const highlightCode = async () => [];'],
  [
    'transcript/tracelink.svelte.ts',
    'export const traceLink = { entry: null };',
  ],
  [
    'transcript/transcript.svelte.ts',
    'export const jsonField = () => undefined;',
  ],
]);

const loaded = new Map();
/** A data URL for a component or module under src/lib, its imports resolved. */
async function load(url) {
  const path = url.href.slice(source.href.length);
  if (loaded.has(path)) return loaded.get(path);
  let code;
  if (stubs.has(path)) code = stubs.get(path);
  else if (path.endsWith('.svelte'))
    code = compile(await readFile(url, 'utf8'), {
      filename: path,
      generate: 'server',
    }).js.code;
  else
    code = stripTypeScriptTypes(await readFile(url, 'utf8'), {
      mode: 'transform',
    });
  const imports = [...code.matchAll(/from (['"])(\.{1,2}\/.*?)\1/g)];
  for (const [whole, , specifier] of imports) {
    const target = await resolve(new URL(specifier, url));
    code = code.replace(whole, `from ${JSON.stringify(await load(target))}`);
  }
  code = code.replace(
    /from (['"])(svelte[^'"]*)\1/g,
    (_, _quote, name) => `from ${JSON.stringify(import.meta.resolve(name))}`,
  );
  const made = moduleURL(code);
  loaded.set(path, made);
  return made;
}
async function resolve(url) {
  for (const suffix of ['', '.ts', '.svelte.ts']) {
    const candidate = new URL(url.href + suffix);
    try {
      await readFile(candidate);
      return candidate;
    } catch {}
  }
  throw new Error(`cannot resolve ${url.href}`);
}
async function component(path) {
  return (await import(await load(new URL(path, source)))).default;
}

const QuestionDock = await component('chat/QuestionDock.svelte');
const LiveFace = await component('LiveFace.svelte');
const SearchCard = await component('SearchCard.svelte');
const ToolStep = await component('chat/ToolStep.svelte');

const set = {
  id: 'set',
  title: 'field edges',
  blocking: true,
  questions: [
    {
      id: 'edges',
      label: 'edges',
      question: 'should every field get the edge?',
      options: [
        { label: 'every field', description: 'one rule' },
        { label: 'only the composer' },
      ],
      recommended: [0],
      multi: false,
    },
    {
      id: 'where',
      label: 'where',
      question: 'where does it show?',
      options: [{ label: 'fields' }, { label: 'menus' }],
      recommended: [],
      multi: true,
    },
  ],
};
function dock(activeIdx, selected) {
  const questions = {
    activeSet: set,
    activeIdx,
    sets: [set],
    collapsed: false,
    submitting: false,
    error: '',
    draft: () => ({ selected, custom: '', useCustom: false }),
    answeredCount: () => 0,
    isAnswered: () => false,
  };
  return render(QuestionDock, { props: { questions } }).body;
}

test('the question dock is a form whose options are radios in a fieldset named by the question', () => {
  const html = dock(0, [1]);
  assert.match(html, /<form[^>]* aria-label="field edges"/);
  assert.match(
    html,
    /<fieldset[^>]*>(<!---->|\s)*<legend[^>]*>should every field get the edge\?<\/legend>/,
  );
  const radios = [...html.matchAll(/<input type="radio"[^>]*>/g)].map(
    ([tag]) => tag,
  );
  assert.equal(radios.length, 2);
  assert.ok(radios.every((tag) => tag.includes('name="set:edges"')));
  assert.deepEqual(
    radios.map((tag) => / checked/.test(tag)),
    [false, true],
  );
  // Each radio is named by its own label: the words of its row.
  assert.match(html, /<label class="opt-row[^"]*"[^>]*><input type="radio"/);
  // The custom row's circle is drawn, not a control.
  assert.match(html, /<span class="opt-ctrl[^"]*" aria-hidden="true">/);
});

test('a question that takes several answers offers checkboxes', () => {
  const html = dock(1, [0]);
  const boxes = html.match(/<input type="checkbox"[^>]*>/g) ?? [];
  assert.equal(boxes.length, 2);
  assert.match(boxes[0], / checked/);
  assert.doesNotMatch(html, /type="radio"/);
});

test('a moving face is an image named for its mood, and its frames are not read', () => {
  const html = render(LiveFace, {
    props: { session: { id: 'session', fast: false }, label: true },
  }).body;
  assert.match(html, /<span[^>]* role="img" aria-label="working"/);
  assert.match(html, /<span class="word[^"]*" aria-hidden="true">working/);
  assert.match(html, /<span class="face kaomoji[^"]*" aria-hidden="true">/);
});

test('every tool step says its status in words: done, failed or running', () => {
  const step = (done, status) =>
    render(ToolStep, {
      props: {
        entry: {
          id: 'entry',
          content_complete: true,
          tool: { name: 'files.find', status, title: '--focus-ring web/src' },
        },
        name: 'files.find',
        done,
        transcript: {},
      },
    }).body;
  const said = (html) =>
    html
      .match(/<button class="line[^>]*>([\s\S]*?)<\/button>/)[1]
      .replace(/<[^>]+>/g, ' ')
      .split(/\s+/)
      .filter(Boolean);
  assert.ok(said(step(true, 'completed')).includes('done'));
  assert.ok(said(step(true, 'failed')).includes('failed'));
  assert.ok(said(step(false, null)).includes('running'));
  assert.match(
    step(true, 'completed'),
    /<span class="sr-only[^"]*">done<\/span>/,
  );
});

test('a search card field is a combobox over its listbox', () => {
  const html = render(SearchCard, {
    props: {
      placeholder: 'find a session',
      ariaControls: 'list',
      ariaActivedescendant: 'list-0',
      children: () => {},
    },
  }).body;
  const [field] = html.match(/<input[^>]*>/);
  assert.match(field, /role="combobox"/);
  assert.match(field, /aria-expanded="true"/);
  assert.match(field, /aria-controls="list"/);
  assert.match(field, /aria-activedescendant="list-0"/);
  assert.match(html, /id="list" role="listbox"/);
});
