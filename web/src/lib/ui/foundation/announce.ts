// One polite live region for the page, for the answer to an action that
// nothing on screen reads out, such as a copy.
let region: HTMLElement | undefined;

/** Has screen readers say `text` once, after what they are reading. */
export function announce(text: string): void {
  if (!region) {
    region = document.createElement('div');
    region.className = 'sr-only';
    region.setAttribute('aria-live', 'polite');
    document.body.append(region);
  }
  const words = region;
  words.textContent = '';
  // A reader hears a change, so the same words twice need the clear between
  // them, and a region made just now needs a moment before it is heard.
  setTimeout(() => (words.textContent = text), 100);
}
