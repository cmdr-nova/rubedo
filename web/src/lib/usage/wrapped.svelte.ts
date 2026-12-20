import { getWrapped, statsSupported, type WrappedState } from '../api';
import { localOffset } from './usage';
import { offerStep, wrappedSeason } from './recap';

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

/**
 * Once per page load: from 1 December, offers this year's wrapped while nobody
 * has seen it. On a page with no key press or click since it loaded, it opens
 * at once: the story when it is counted, or a loading card while the daemon
 * still counts, which rolls into the story. Otherwise, and after that card is
 * skipped, a toast offers it once it is counted. Asks every ten seconds while
 * the overlay is closed; any failure stays quiet.
 */
export async function offerWrapped(now = new Date()) {
  if (!wrappedSeason(now) || !(await statsSupported())) return;
  const year = now.getFullYear();
  let touched = false;
  const touch = () => (touched = true);
  const kinds = ['keydown', 'pointerdown'];
  for (const kind of kinds) addEventListener(kind, touch, { capture: true });
  try {
    for (let poll = 0; poll < POLLS; poll++) {
      if (poll) await new Promise((done) => setTimeout(done, POLL_MS));
      // An open overlay asks for itself.
      if (recap.wrapped) continue;
      let state: WrappedState;
      try {
        state = await getWrapped(year, localOffset(now));
      } catch {
        return;
      }
      if (recap.wrapped) continue;
      const step = offerStep(state, touched);
      if (step === 'story' || step === 'loading') openWrapped(year, state);
      if (step === 'toast') recap.ready = year;
      if (step !== 'loading' && step !== 'wait') return;
    }
  } finally {
    for (const kind of kinds)
      removeEventListener(kind, touch, { capture: true });
  }
}
