import type { Step } from './blocks';

// A finished turn as a strip of bars, each as wide as its step took.

export type BarKind = 'thinking' | 'looking' | 'working' | 'failed' | 'writing';
export interface Bar {
  kind: BarKind;
  ms: number;
}
type Call = Extract<Step, { kind: 'tool' }>;

/** A shorter turn has no shape worth drawing. */
export const RIBBON_MS = 2 * 60_000;

/** A step under this share of the turn joins a neighbour as short as itself. */
const SLIVER = 0.02;
const LOOKING = new Set(['read', 'list', 'search', 'web', 'skill']);

const time = (stamp: string | null | undefined) => Date.parse(stamp ?? '') || 0;

/** Whether a call only looked at things, by what its trace recorded. */
function looked({ trace }: Call): boolean {
  return (
    !!trace?.activities.length &&
    !trace.changes.length &&
    trace.activities.every(({ kind }) => LOOKING.has(kind))
  );
}

/**
 * The bars of a turn that ended at `end`, in order. What is left after its last
 * step went to writing the reply. Short steps share a bar, so a turn of
 * hundreds stays readable, but a failed one always keeps its own.
 */
export function barsOf(
  steps: Step[],
  end: number,
  failed: (call: Call) => boolean,
): Bar[] {
  const all: Bar[] = [];
  let reached = 0;
  for (const step of steps) {
    if (step.kind === 'thinking') {
      const ms = step.ms ?? 0;
      all.push({ kind: 'thinking', ms });
      if (reached) reached += ms;
    } else if (step.kind === 'tool') {
      const to = time(step.entry.created_at);
      const from = time(step.entry.tool?.started_at) || to;
      const kind = failed(step)
        ? 'failed'
        : looked(step)
          ? 'looking'
          : 'working';
      all.push({ kind, ms: Math.max(0, to - from) });
      reached = to;
    }
  }
  if (reached && end > reached)
    all.push({ kind: 'writing', ms: end - reached });

  const sliver = all.reduce((sum, bar) => sum + bar.ms, 0) * SLIVER;
  const bars: Bar[] = [];
  let longest = 0;
  for (const bar of all) {
    const last = bars.at(-1);
    const joins =
      last &&
      last.ms < sliver &&
      bar.ms < sliver &&
      last.kind !== 'failed' &&
      bar.kind !== 'failed';
    if (!joins) {
      bars.push({ ...bar });
      longest = bar.ms;
      continue;
    }
    // The longest step in a shared bar gives it its colour.
    if (bar.ms > longest) {
      last.kind = bar.kind;
      longest = bar.ms;
    }
    last.ms += bar.ms;
  }
  return bars;
}
