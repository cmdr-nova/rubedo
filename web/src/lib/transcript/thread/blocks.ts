import type { HistoryEntry, ShellCommand } from '../../api';
import type { LiveFrame } from '../../ui/foundation/liveText';
import type { Trace } from '../burst';
import type { Mood } from '../moods';
import type { StartedGroup } from './agentTree';

// What a chat draws: blocks read from history and the live stream, and the
// groups a thread shows them in.

/** Why a turn failed: the error's own words, and all it said. */
export type Failure = { text: string; detail: string };

export type Block =
  | {
      kind: 'user';
      key: string;
      text: string;
      images: Picture[];
      /** Cards for the generic files sent, from the payload or the entry's metadata. */
      files: { name: string; size: number }[];
      from: string | null;
      mail?: {
        senderId: string | null;
        /** From a webhook or an extension's channel, not an agent. */
        external: boolean;
        /** A child's answer to its parent. */
        answer: boolean;
      } | null;
      turnType?: HistoryEntry['turn_type'];
      gap: string | null;
      at: number;
      state: 'sending' | 'sent' | 'seen' | 'failed';
      error?: string;
      skill?: string;
    }
  | {
      kind: 'assistant';
      key: string;
      text: string;
      speaker?: string;
      plate: boolean;
      frame?: LiveFrame;
      phase: HistoryEntry['phase'];
      /** When the entry was written; a reply still streaming has none. */
      at?: number;
    }
  | { kind: 'thinking'; key: string; text: string; ms: number | null }
  | {
      kind: 'tool';
      key: string;
      name: string;
      entry: HistoryEntry;
      done: boolean;
      trace?: Trace;
    }
  | {
      kind: 'note';
      key: string;
      text: string;
      title?: string;
      jobSummary?: string;
    }
  | { kind: 'compaction'; key: string; text: string }
  | ({ kind: 'failure'; key: string } & Failure)
  | {
      kind: 'end';
      key: string;
      turnId: string | null;
      from: number;
      mood: Mood;
      seed: number;
      elapsedMs: number;
      tools: number;
      text: string;
      changed: { files: number; added: number; removed: number };
      /** What the turn did, when the chat folds it into this sign-off. */
      steps?: Step[];
    }
  | {
      kind: 'progress';
      key: string;
      name: string;
      title?: string | null;
      preview: string;
    }
  | { kind: 'shell'; key: string; command: ShellCommand; at?: number };

/** One thing a turn did, or that reached it, in the order it happened. */
export type Step = Block | StartedGroup;

export type Group =
  /** A turn's run of thinking and tool use, drawn as one collapsible step list. */
  | { kind: 'work'; key: string; steps: Step[] }
  /** What folded steps made that the reader sees, where they made it. */
  | { kind: 'output'; key: string; steps: Block[] }
  | StartedGroup
  | Block;

/** The steps a group folds away. */
export const foldedIn = (group: Group): Step[] =>
  group.kind === 'work' || group.kind === 'end' ? (group.steps ?? []) : [];

/** an audio or video clip uses this too, told apart by `mime`. */
export interface Picture {
  src: string;
  width?: number;
  height?: number;
  mime?: string;
}

/** A running call's words: its title, or the first line of what it runs. */
export function progressLabel(step: {
  title?: string | null;
  preview: string;
}): string {
  if (step.title) return step.title;
  return (
    step.preview
      .split('\n')
      .find((line) => line.trim())
      ?.trim() ?? ''
  );
}

/** What the newest thought or call in hand is, in a few words. */
export function doingNow(steps: Step[]): string {
  const step = steps.findLast(
    ({ kind }) => kind === 'thinking' || kind === 'tool' || kind === 'progress',
  );
  if (step?.kind === 'tool') return step.entry.tool?.title || step.name;
  if (step?.kind === 'progress') return progressLabel(step) || step.name;
  return step ? 'thinking' : '';
}

/** What last reached the turn, for steps that hold no work of its own. */
export function arrival(steps: Step[]): string {
  const step = steps.at(-1);
  if (step?.kind === 'user')
    return `received mail from ${step.from?.trim() || 'a subagent'}`;
  return (step?.kind === 'note' && step.jobSummary) || '';
}

/** The calls among some steps, as their transcript entries. */
export const callsIn = (steps: Step[]) =>
  steps.flatMap((step) => (step.kind === 'tool' ? [step.entry] : []));
