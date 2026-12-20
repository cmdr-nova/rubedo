import { getWrapped, statsSupported, type WrappedState } from '../api';
import { localOffset } from './usage';
import { shouldOffer, wrappedSeason } from './recap';

// Where the yearly recap opens from (robot-docs/web.md#stats-and-wrapped): the
// page's own offer once a year, /wrapped and /stats in the composer, and the
// palette. The page draws what this holds; App sets `openStats`, since where
// stats open depends on the layout.

export const recap = $state<{
  /** The year whose wrapped is on screen, with the state it opened with. */
  wrapped: { year: number; state: WrappedState | null } | null;
  /** A year whose wrapped finished counting after the page asked; a toast offers it. */
  ready: number | null;
  openStats: () => void;
}>({ wrapped: null, ready: null, openStats: () => {} });

export function openWrapped(
  year = new Date().getFullYear(),
  state: WrappedState | null = null,
) {
  recap.ready = null;
  recap.wrapped = { year, state };
}

export function closeWrapped() {
  recap.wrapped = null;
}

const POLL_MS = 10_000;
const POLLS = 120;
/** Counted within this long of loading, the year still opens on an untouched page. */
const TAKEOVER_MS = 180_000;

/**
 * Once per page load: from 1 December, opens this year's wrapped when it is
 * offered, nobody has seen it and it is counted. While the daemon is still
 * counting it asks again every ten seconds. Counted within three minutes, before
 * the person has pressed a key or clicked, it still opens; otherwise a toast
 * offers it rather than taking the screen. Any failure stays quiet.
 */
export async function offerWrapped(now = new Date()) {
  if (!wrappedSeason(now) || !(await statsSupported())) return;
  const year = now.getFullYear();
  const started = Date.now();
  let touched = false;
  const touch = () => (touched = true);
  const kinds = ['keydown', 'pointerdown'];
  for (const kind of kinds) addEventListener(kind, touch, { capture: true });
  try {
    for (let poll = 0; poll < POLLS; poll++) {
      let state: WrappedState;
      try {
        state = await getWrapped(year, localOffset(now));
      } catch {
        return;
      }
      // Opened some other way meanwhile: nothing left to offer.
      if (recap.wrapped) return;
      if (shouldOffer(state)) {
        if (!touched && Date.now() - started <= TAKEOVER_MS)
          openWrapped(year, state);
        else recap.ready = year;
        return;
      }
      if (state.seen || state.status !== 'computing') return;
      await new Promise((done) => setTimeout(done, POLL_MS));
    }
  } finally {
    for (const kind of kinds)
      removeEventListener(kind, touch, { capture: true });
  }
}
