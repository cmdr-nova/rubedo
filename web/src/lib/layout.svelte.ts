import { prefs } from './prefs.svelte';

// On a small screen the client is a plain chat app unless the canvas is
// asked for in settings: the session list, then one session's chat, with the
// browser's back button between them. With a mouse that means a window under
// 760px. On a touch screen it means a phone, upright or turned on its side:
// under 600px across, or under 500px tall. A tablet, or a foldable opened
// out, gets the canvas.
const NARROW =
  '(hover: hover) and (max-width: 760px), (max-width: 599px), (pointer: coarse) and (max-height: 499px)';
// A touch screen too narrow to keep the sessions beside the canvas, or a
// foldable held open across its fold: the sessions slide over the canvas
// instead, and go once a session is picked.
const COMPACT =
  '(hover: none) and (max-width: 1023px), (horizontal-viewport-segments: 2)';

class Layout {
  #narrow = $state(matchMedia(NARROW).matches);
  phone = $derived(this.#narrow && !prefs.canvasOnPhone);
  /** A touch screen showing the canvas with little room beside it. */
  compact = $state(matchMedia(COMPACT).matches);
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
    matchMedia(NARROW).addEventListener(
      'change',
      (event) => (this.#narrow = event.matches),
    );
    matchMedia(COMPACT).addEventListener(
      'change',
      (event) => (this.compact = event.matches),
    );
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
