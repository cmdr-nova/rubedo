// Which ⌥ chords the board takes from a text field, on every layout.
import assert from 'node:assert/strict';
import test from 'node:test';
import { check, fc } from '../../property.mjs';
import { chords } from './tiles-fixture.mjs';

const { fieldChord } = chords;

const CODES = [
  'KeyH',
  'KeyJ',
  'KeyK',
  'KeyL',
  'KeyR',
  'KeyF',
  'KeyC',
  'KeyG',
  'KeyP',
  'KeyA',
  'Slash',
  'Comma',
  'Period',
  'BracketLeft',
  'BracketRight',
  'Minus',
  'Equal',
  'Digit0',
  'Numpad0',
  'ArrowLeft',
  'ArrowUp',
];
/** Characters people type with ⌥ (or AltGr) on some layout. */
const PROSE = [
  '“',
  '‘',
  '”',
  '’',
  '–',
  '—',
  'ç',
  'Ç',
  '≤',
  '≥',
  '÷',
  '¿',
  '≠',
  '±',
  'º',
  '©',
  'π',
  '@',
  '€',
  '|',
  '[',
  ']',
  '{',
  '}',
  '\\',
  '~',
  'ł',
  'ß',
  'æ',
  'ø',
];

const chord = fc.record({
  code: fc.constantFrom(...CODES),
  key: fc.oneof(
    fc.constantFrom(
      ...PROSE,
      'ArrowLeft',
      'ArrowRight',
      'ArrowUp',
      'ArrowDown',
    ),
    fc.string({ maxLength: 2 }),
  ),
  altKey: fc.boolean(),
  ctrlKey: fc.boolean(),
  metaKey: fc.boolean(),
  isComposing: fc.boolean(),
});

test('a field keeps every character a layout types with Alt or AltGr', () => {
  check(
    fc.property(chord, fc.boolean(), (event, mac) => {
      if (!fieldChord(event, mac)) return;
      assert.ok(event.altKey && !event.metaKey && !event.isComposing);
      assert.ok(
        !PROSE.includes(event.key) ||
          (/^[[\]{}]$/.test(event.key) && !mac && /^Bracket/.test(event.code)),
      );
      if (!mac) assert.ok(!event.ctrlKey, 'AltGr on Windows is Ctrl+Alt');
      assert.ok(!event.key.startsWith('Arrow'), 'Alt+arrow is the field’s');
    }),
  );
});

test('the board takes its chords where Alt types nothing, and a US Mac’s unwritten ones', () => {
  const press = (code, key, mods = {}) => ({
    code,
    key,
    altKey: true,
    ctrlKey: false,
    metaKey: false,
    isComposing: false,
    ...mods,
  });
  for (const [code, key] of [
    ['KeyH', 'h'],
    ['KeyL', 'L'],
    ['KeyR', 'r'],
    ['KeyC', 'c'],
    ['Comma', ','],
    ['BracketRight', '}'],
  ])
    assert.ok(fieldChord(press(code, key), false), `${code} ${key}`);
  for (const [code, key] of [
    ['KeyH', '˙'],
    ['KeyJ', '∆'],
    ['KeyR', '®'],
    ['KeyF', 'Ï'],
  ])
    assert.ok(fieldChord(press(code, key), true), `${code} ${key} on a Mac`);
  // Alt with an arrow moves or selects by word or line in the field.
  for (const key of ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown'])
    for (const mac of [false, true])
      for (const shiftKey of [false, true])
        assert.ok(
          !fieldChord(press(key, key, { shiftKey }), mac),
          `Alt+${shiftKey ? 'Shift+' : ''}${key} stays the field's`,
        );
  // A US Mac's prose characters, a German Mac's @ and Windows' AltGr stay the field's.
  for (const [code, key] of [
    ['Minus', '–'],
    ['BracketLeft', '“'],
    ['KeyC', 'ç'],
    ['Comma', '≤'],
    ['KeyL', '@'],
  ])
    assert.ok(!fieldChord(press(code, key), true), `${code} ${key} on a Mac`);
  assert.ok(!fieldChord(press('Slash', '¿', { ctrlKey: true }), false));
  assert.ok(
    !fieldChord(press('Minus', '-'), false),
    'zoom stays out of fields',
  );
});
