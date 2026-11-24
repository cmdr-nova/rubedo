import { typing } from './keys';

// Whether this screen has keys to press, so its key hints are worth showing.
// A mouse or a trackpad says so at once (a tablet in a keyboard case with a
// trackpad reports a fine pointer). A keyboard alone only says so when a key
// is pressed outside a text field, where an on-screen keyboard never types;
// that is remembered, since a tablet that had its keyboard once usually has
// it again. Without either, <html> carries data-touch, and the top bar, the
// rail, the empty board and the canvas bar show touch gestures instead.
const POINTER = '(any-hover: hover), (any-pointer: fine)';
const SEEN = 'albedo.keyboard';

const pointer = matchMedia(POINTER);
let typed = false;
try {
  typed = localStorage.getItem(SEEN) === 'seen';
} catch {
  // Storage can be blocked; the key press still counts for this visit.
}

function sync() {
  document.documentElement.toggleAttribute(
    'data-touch',
    !pointer.matches && !typed,
  );
}

pointer.addEventListener('change', sync);
addEventListener(
  'keydown',
  (event) => {
    if (typed || event.isComposing || event.key === 'Unidentified') return;
    if (typing(event)) return;
    typed = true;
    try {
      localStorage.setItem(SEEN, 'seen');
    } catch {
      // As above.
    }
    sync();
  },
  { capture: true },
);
sync();
