import { getWrapped, statsSupported, type WrappedState } from '../api';
import { localOffset } from '../usage/usage';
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

const POLL_MS = 30_000;
const POLLS = 40;

/**
 * Once per page load: from 1 December, opens this year's wrapped when it is
 * offered, nobody has seen it and it is counted. While the daemon is still
 * counting it asks again every half minute and, once counted, offers it with
 * a toast rather than taking the screen. Any failure stays quiet.
 */
export async function offerWrapped(now = new Date()) {
  if (!wrappedSeason(now) || !(await statsSupported())) return;
  const year = now.getFullYear();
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
      if (poll === 0) openWrapped(year, state);
      else recap.ready = year;
      return;
    }
    if (state.seen || state.status !== 'computing') return;
    await new Promise((done) => setTimeout(done, POLL_MS));
  }
}
