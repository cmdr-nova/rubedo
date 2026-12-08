// Which of the board's ⌥ chords a text field gives up (App.svelte). The board
// takes a key from a field only when the field would not have typed anything
// worth keeping with it, so no layout loses a character to the board.

/** What a key press says about itself; a KeyboardEvent is one. */
export type Chord = Pick<
  KeyboardEvent,
  'code' | 'key' | 'altKey' | 'ctrlKey' | 'metaKey' | 'isComposing'
>;

/**
 * Elsewhere ⌥ types nothing on a US layout, so the key is still its plain
 * character (and its ⇧ one). A layout whose ⌥ types something leaves the
 * key with the field.
 */
const PLAIN: Record<string, string> = {
  KeyH: 'hH',
  KeyJ: 'jJ',
  KeyK: 'kK',
  KeyL: 'lL',
  KeyR: 'rR',
  KeyF: 'fF',
  KeyC: 'cC',
  KeyG: 'gG',
  KeyP: 'pP',
  Slash: '/?',
  Comma: ',<',
  Period: '.>',
  BracketLeft: '[{',
  BracketRight: ']}',
};

/**
 * On a Mac ⌥ always types, so the board takes only the keys whose US ⌥
 * characters nobody writes: H, J, K, L, R and F. Quotes, dashes, ç, ≤ and
 * the rest stay the field's, and another layout's characters never match.
 */
const MAC: Record<string, string> = {
  KeyH: '˙Ó',
  KeyJ: '∆Ô',
  KeyK: '˚\uf8ff',
  KeyL: '¬Ò',
  KeyR: '®‰',
  KeyF: 'ƒÏ',
};

/** Whether the board takes `chord` from a text field, on a Mac or not. */
export function fieldChord(chord: Chord, mac: boolean): boolean {
  if (!chord.altKey || chord.metaKey || chord.isComposing) return false;
  // Alt with an arrow is the field's (moving or selecting by word or line);
  // only letters and punctuation reach the board.
  if (mac) return !!MAC[chord.code]?.includes(chord.key);
  // Ctrl with Alt is AltGr on Windows: it types a character.
  if (chord.ctrlKey) return false;
  return !!PLAIN[chord.code]?.includes(chord.key);
}
