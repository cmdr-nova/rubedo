import {
  chooseHistoryCompression,
  getHistoryCompression,
  historyCompressionSupported,
  type HistoryCompression,
} from '../api';

// The transcripts a home saved before the daemon compressed them
// (robot-docs/sessions.md#compressed-payloads). The daemon leaves them alone
// until a person chooses; OldTranscripts.svelte draws what this holds.

type Shown = 'ask' | 'running' | 'failed' | 'finished' | 'refused';

export const oldTranscripts = $state<{
  state: HistoryCompression | null;
  /** What the toast is about, or null while it says nothing. */
  shown: Shown | null;
}>({ state: null, shown: null });

const POLL_MS = 2_000;
// A daemon that just started may still be measuring, and answers `none` until
// it knows.
const UNREADY_MS = 10_000;
const UNREADY_POLLS = 6;

const pause = (ms: number) => new Promise((done) => setTimeout(done, ms));

let watching = false;

/** Once per page load: asks, or follows a run that is already going on. */
export async function offerCompression() {
  if (!(await historyCompressionSupported())) return;
  for (let poll = 0; poll < UNREADY_POLLS; poll++) {
    if (poll) await pause(UNREADY_MS);
    let state: HistoryCompression;
    try {
      state = await getHistoryCompression();
    } catch {
      continue;
    }
    if (state.status === 'none') continue;
    oldTranscripts.state = state;
    if (state.status === 'undecided') oldTranscripts.shown = 'ask';
    if (state.status === 'failed') oldTranscripts.shown = 'failed';
    if (state.status === 'running') await watch();
    return;
  }
}

export async function choose(choice: 'compress' | 'keep') {
  try {
    oldTranscripts.state = await chooseHistoryCompression(choice);
  } catch {
    oldTranscripts.shown = 'refused';
    return;
  }
  if (oldTranscripts.state.status === 'running') await watch();
}

/** Reads until the run ends. Closing its toast hides the progress, not the end. */
async function watch() {
  oldTranscripts.shown = 'running';
  if (watching) return;
  watching = true;
  while (oldTranscripts.state?.status === 'running') {
    await pause(POLL_MS);
    try {
      oldTranscripts.state = await getHistoryCompression();
    } catch {
      // The daemon may be restarting; it carries on where it was.
    }
  }
  watching = false;
  const ended = oldTranscripts.state?.status;
  oldTranscripts.shown =
    ended === 'finished' || ended === 'failed' ? ended : null;
}
