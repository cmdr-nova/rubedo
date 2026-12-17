import type { Session } from '../api';
import { FRAME_MS, frames, type Mood } from './moods';

// One clock for every animated face on the page, so they step together and
// a page with many windows still wakes only twice a second, pausing while the
// tab is hidden.
class Clock {
  tick = $state(0);
  #timer: ReturnType<typeof setInterval> | undefined;
  #users = 0;
  #onVisibility = () => {
    if (!document.hidden && this.#users > 0) this.tick++;
    this.#sync();
  };

  #sync() {
    const active = this.#users > 0 && !document.hidden;
    if (active && !this.#timer) {
      this.#timer = setInterval(() => this.tick++, FRAME_MS);
    } else if (!active && this.#timer) {
      clearInterval(this.#timer);
      this.#timer = undefined;
    }
  }

  use() {
    if (this.#users++ === 0) {
      document.addEventListener('visibilitychange', this.#onVisibility);
      this.#sync();
    }
    return () => {
      if (--this.#users === 0) {
        document.removeEventListener('visibilitychange', this.#onVisibility);
        this.#sync();
      }
    };
  }
}

export const clock = new Clock();

class Motion {
  reduced = $state(
    typeof matchMedia === 'function' &&
      matchMedia('(prefers-reduced-motion: reduce)').matches,
  );

  constructor() {
    if (typeof matchMedia !== 'function') return;
    const query = matchMedia('(prefers-reduced-motion: reduce)');
    query.addEventListener('change', (event) => {
      this.reduced = event.matches;
    });
  }
}

export const motion = new Motion();

/**
 * Whether a session has a turn in hand. The daemon reports preparing,
 * generating (the model is thinking or writing), running (a tool),
 * compacting and interrupting; only idle is at rest.
 */
export function busy(session: Session | undefined): boolean {
  const phase = session?.status?.phase;
  return !!phase && phase !== 'idle';
}

/** What a busy session is doing now, from its phase and the tail of its activity. */
export function liveMood(session: Session | undefined): Mood {
  switch (session?.status?.phase) {
    case 'preparing':
      return 'preparing';
    case 'compacting':
      return 'compacting';
    case 'interrupting':
      return 'stopping';
    case 'running':
      return 'working';
  }
  const line = session?.activity?.lines.findLast((candidate) =>
    candidate.text.trim(),
  );
  return line?.kind === 'thinking' || !line
    ? 'thinking'
    : line.kind === 'tool'
      ? 'working'
      : 'responding';
}

// Each stretch of one mood draws its animation at random, as the TUI does, and
// keeps it while the mood holds.
const stretches = new Map<
  string,
  { mood: Mood; fast: boolean; frames: string[] }
>();

/** The frames a session's face plays for its current mood. */
export function liveFrames(
  sessionId: string,
  mood: Mood,
  fast = false,
): string[] {
  let stretch = stretches.get(sessionId);
  if (stretch?.mood !== mood || stretch.fast !== fast)
    stretches.set(
      sessionId,
      (stretch = {
        mood,
        fast,
        frames: frames(mood, Math.floor(Math.random() * 2 ** 48), fast),
      }),
    );
  return stretch.frames;
}
