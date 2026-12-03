import { typing } from './keys';

// A fine pointer or recent keyboard input makes shortcuts worth showing.
const POINTER = '(any-hover: hover), (any-pointer: fine)';
const pointer = matchMedia(POINTER);
let typed = false;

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
    sync();
  },
  { capture: true },
);
sync();
addEventListener(
  'pointerdown',
  (event) => {
    if (event.pointerType !== 'touch' || !typed) return;
    typed = false;
    sync();
  },
  { capture: true },
);
