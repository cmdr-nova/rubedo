import { prefs } from './prefs.svelte';

// On a small screen the client is a plain chat app unless the canvas is
// asked for in settings: the session list, then one session's chat, with the
// browser's back button between them. With a mouse that means a window under
// 760px. On a touch screen it means a phone held upright, under 600px across:
// a phone on its side, a foldable opened out and a tablet get the canvas,
// as a small desk.
const NARROW = '(hover: hover) and (max-width: 760px), (max-width: 599px)';
// A touch screen too narrow to keep the sessions beside the canvas: they
// slide over it instead, and go once a session is picked.
const COMPACT = '(hover: none) and (max-width: 1023px)';
// A foldable opened out: a touch screen near square, or one the browser says
// spans a fold. Its two halves are two panes, the sessions on one and the
// open chat docked on the other, so nothing sits across the hinge.
const SPLIT =
  '(pointer: coarse) and (min-width: 600px) and (max-width: 1023px) and (min-height: 600px) and (min-aspect-ratio: 4/5) and (max-aspect-ratio: 13/10), (horizontal-viewport-segments: 2)';
// A finger is the main way to point, even with a keyboard or trackpad at hand.
const COARSE = '(pointer: coarse)';

const watch = (query: string, set: (matches: boolean) => void) =>
  matchMedia(query).addEventListener('change', (event) => set(event.matches));

class Layout {
  #narrow = $state(matchMedia(NARROW).matches);
  phone = $derived(this.#narrow && !prefs.canvasOnPhone);
  #compact = $state(matchMedia(COMPACT).matches);
  /** An opened foldable: the sessions and the open chat as two panes. */
  split = $state(matchMedia(SPLIT).matches);
  /** A touch screen showing the canvas with little room beside it. */
  compact = $derived(this.#compact && !this.split);
  /** A finger is the main pointer: what waits on you is kept within reach. */
  coarse = $state(matchMedia(COARSE).matches);
  /** The session open on the phone, or none for the list. */
  session = $state<string | null>(history.state?.session ?? null);
  /** The session open full-screen over the canvas, or none. */
  focus = $state<string | null>(null);
  /**
   * A quick answer picked from the list, waiting for its chat to open and
   * send it. It lives here and not in the history entry, so going back and
   * forward again never sends it twice.
   */
  reply = $state<{ session: string; text: string } | null>(null);

  constructor() {
    watch(NARROW, (matches) => (this.#narrow = matches));
    watch(COMPACT, (matches) => (this.#compact = matches));
    watch(SPLIT, (matches) => (this.split = matches));
    watch(COARSE, (matches) => (this.coarse = matches));
    addEventListener(
      'popstate',
      (event) => (this.session = event.state?.session ?? null),
    );
  }

  open(sessionId: string) {
    if (this.session === sessionId) return;
    history.pushState({ session: sessionId }, '');
    this.session = sessionId;
  }

  /** Opens a chat and sends it `text`, once, as if typed there. */
  answer(sessionId: string, text: string) {
    this.reply = { session: sessionId, text };
    this.open(sessionId);
  }

  /**
   * Leaves `text` for `sessionId`'s chat to send once it has read its
   * history, for a list on the canvas that opens the chat itself.
   */
  queue(sessionId: string, text: string) {
    this.reply = { session: sessionId, text };
  }

  /** The waiting quick answer for `sessionId`, taken so it is sent only once. */
  takeReply(sessionId: string): string | null {
    if (this.reply?.session !== sessionId) return null;
    const { text } = this.reply;
    this.reply = null;
    return text;
  }

  back() {
    if (history.state?.session) history.back();
    else this.session = null;
  }

  focusSession(sessionId: string) {
    this.focus = sessionId;
  }

  unfocus() {
    this.focus = null;
  }
}

export const layout = new Layout();
