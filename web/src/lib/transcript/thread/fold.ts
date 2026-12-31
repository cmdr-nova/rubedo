import { summarizeJobNote } from '../../runtime/job-note';
import type { Block, Group, Step } from './blocks';

// How the blocks of a transcript become the rows of a thread. Work reads as one
// line between messages. With traces collapsed, the thread holds what was said
// and what was made, and the rest of a turn folds into its sign-off.

/** The thread with each run of thinking and tool use as one work group. */
export function groupWork(blocks: Block[]): Group[] {
  const groups: Group[] = [];
  for (const block of blocks) {
    const last = groups.at(-1);
    if (
      block.kind === 'thinking' ||
      block.kind === 'tool' ||
      block.kind === 'progress'
    ) {
      if (last?.kind === 'work') last.steps.push(block);
      else
        groups.push({
          kind: 'work',
          key: last ? `work:${last.key}` : `work:from:${block.key}`,
          steps: [block],
        });
    } else if (block.kind === 'note') {
      // Job and cell completions arrive as a run of notes; one row covers them.
      const summary = summarizeJobNote(block.text);
      if (summary === null) groups.push(block);
      else if (last?.kind === 'note' && last.jobSummary) {
        last.text = `${last.text}\n${block.text}`;
        last.jobSummary = summarizeJobNote(last.text) ?? last.jobSummary;
      } else
        groups.push({
          kind: 'note',
          key: block.key,
          text: block.text,
          jobSummary: summary,
        });
    } else groups.push(block);
  }
  return groups;
}

type End = Extract<Block, { kind: 'end' }>;

/** A turn that only did work, so its sign-off can wait for the next one's. */
const quiet = (end: End) => !end.text && !end.changed.files;

/** Whether a reply follows the same speaker's last one, now that the mail between them is folded. */
function speaksOn(
  groups: Group[],
  reply: Extract<Block, { kind: 'assistant' }>,
) {
  const last = groups.findLast(({ kind }) => kind !== 'output');
  return (
    last?.kind === 'assistant' &&
    (!reply.speaker || !last.speaker || reply.speaker === last.speaker)
  );
}

/**
 * The thread with each turn's steps moved into its sign-off, and the steps no
 * sign-off holds yet. A step that made something the reader sees also stays
 * where it was made. Subagent mail can wake a session many times without a
 * word said, so a quiet turn gives its steps to the turn that follows it.
 */
export function foldTurns(
  blocks: Step[],
  {
    letter,
    shows,
    open,
  }: {
    /** Whether a message is mail from a subagent. */
    letter: (block: Extract<Block, { kind: 'user' }>) => boolean;
    /** Whether a step made an artifact, a display or a picture. */
    shows: (step: Block) => boolean;
    /** Whether the last turn is still going. */
    open: boolean;
  },
): { groups: Group[]; steps: Step[] } {
  const groups: Group[] = [];
  let steps: Step[] = [];
  let from = 0;
  let carried = { elapsedMs: 0, tools: 0 };

  const resume = () => {
    const last = groups.at(-1);
    if (last?.kind !== 'end' || !quiet(last)) return;
    groups.pop();
    steps = [...(last.steps ?? [])];
    from = groups.length;
    carried = last;
  };
  const fold = (step: Step) => {
    if (!steps.length) from = groups.length;
    steps.push(step);
  };

  for (const block of blocks) {
    switch (block.kind) {
      case 'thinking':
      case 'progress':
        resume();
        fold(block);
        break;
      case 'tool': {
        resume();
        fold(block);
        if (!shows(block)) break;
        const last = groups.at(-1);
        if (last?.kind === 'output') last.steps.push(block);
        else
          groups.push({
            kind: 'output',
            key: `output:${block.key}`,
            steps: [block],
          });
        break;
      }
      case 'user':
        if (letter(block)) {
          resume();
          fold(block);
        } else groups.push(block);
        break;
      case 'note': {
        const jobSummary = summarizeJobNote(block.text);
        if (jobSummary === null) groups.push(block);
        else {
          resume();
          fold({ ...block, jobSummary });
        }
        break;
      }
      case 'started':
        // One started by a click between turns has no work to fold into.
        if (steps.length) fold(block);
        else groups.push(block);
        break;
      case 'assistant':
        resume();
        groups.push(
          block.plate && speaksOn(groups, block)
            ? { ...block, plate: false }
            : block,
        );
        break;
      case 'end':
        groups.push(
          steps.length
            ? {
                ...block,
                elapsedMs: block.elapsedMs + carried.elapsedMs,
                tools: block.tools + carried.tools,
                steps,
              }
            : block,
        );
        steps = [];
        carried = { elapsedMs: 0, tools: 0 };
        break;
      default:
        groups.push(block);
    }
  }
  // A turn that stopped before it did anything signs nothing off.
  if (!open && steps.length) {
    groups.splice(from, 0, {
      kind: 'work',
      key: `work:from:${steps[0].key}`,
      steps,
    });
    steps = [];
  }
  return { groups, steps };
}
