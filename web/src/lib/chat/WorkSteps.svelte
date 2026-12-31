<script lang="ts">
  import type { Session } from '../api';
  import { summarize, type Step as Did } from '../transcript/burst';
  import {
    arrival,
    callsIn,
    doingNow,
    type Step,
  } from '../transcript/thread/blocks';
  import {
    jsonField,
    type Displayed,
    type Made,
    type Transcript,
  } from '../transcript/transcript.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { traceLink } from '../transcript/tracelink.svelte';
  import { readTraces } from '../transcript/thread/inView';
  import StepList from './StepList.svelte';
  import WorkOutputs from './WorkOutputs.svelte';

  // A turn's thinking and tool use between two messages, read as one line of
  // what it did. The run still going stays open so it can be watched.
  let {
    block,
    steps,
    live,
    transcript,
    session,
    onreview,
    onartifact,
    ondisplay,
  }: {
    /** The thread's key for this stretch, which the chat finds its place by. */
    block: string;
    steps: Step[];
    live: boolean;
    transcript: Transcript;
    session: Session | undefined;
    onreview?: (turnId: string, from: number, path?: string) => void;
    onartifact: (made: Made) => void;
    ondisplay?: (shown: Displayed) => void;
  } = $props();

  let chosen = $state<boolean | null>(null);
  // A line is folded until clicked, which shows it whole and keeps this
  // stretch open when a tool call or prose follows.
  let whole = $state(new Set<string>());
  const open = $derived(chosen ?? (live || whole.size > 0));
  const current = $derived(doingNow(steps) || 'working');
  const tools = $derived(callsIn(steps));
  const summary = $derived(
    summarize(
      steps.flatMap((step): Did[] => {
        if (step.kind === 'thinking')
          return [{ kind: 'thinking', ms: step.ms }];
        if (step.kind === 'tool')
          return [
            {
              kind: 'tool',
              name: step.name,
              title: step.entry.tool?.title,
              args: jsonField(step.entry, 'arguments') as
                Record<string, unknown> | undefined,
              trace: step.trace,
            },
          ];
        return [];
      }),
      session?.workspace ?? '',
    ),
  );

  const did = $derived(summary.text || arrival(steps) || 'worked');

  // The counts open the turn's review, on the first file this stretch changed.
  const turnId = $derived(
    tools.find((entry) => entry.turn_id)?.turn_id ?? null,
  );
  function review() {
    const from = turnId ? transcript.turnStart(turnId) : null;
    const path = steps
      .flatMap((step) =>
        step.kind === 'tool' ? (step.trace?.changes ?? []) : [],
      )
      .find((change) => change.path)?.path;
    if (turnId && from !== null) onreview?.(turnId, from, path);
  }

  // A call picked in a trace opens this stretch, which brings it into view.
  $effect(() => {
    const entry = traceLink.reveal;
    if (entry && tools.some((tool) => tool.id === entry)) chosen = true;
  });
</script>

<div
  class="work"
  data-block={block}
  data-tools={tools.map((tool) => tool.id).join(' ')}
  {@attach readTraces(tools, (calls) => transcript.skim(calls))}
>
  <div class="head">
    <button
      class="line"
      onclick={(event) => {
        // The chat keeps this header still while the stretch opens or closes.
        event.currentTarget.dispatchEvent(new Event('hold', { bubbles: true }));
        chosen = !open;
      }}
      aria-expanded={open}
      title={live && !open ? current : did}
    >
      <Icon name="chevron-right" size={14} class="chev" />
      {#if live && !open}<span class="text">{current}</span>
      {:else}<span class="text">{did}</span>{/if}
    </button>
    {#if onreview && (summary.added || summary.removed)}
      <button
        class="counts"
        onclick={review}
        title="show these changes in the review"
        aria-label="review the changes: {summary.added} {summary.added === 1
          ? 'line'
          : 'lines'} added, {summary.removed} removed"
      >
        <span class="added">+{summary.added}</span>
        <span class="removed">−{summary.removed}</span>
      </button>
    {/if}
  </div>
  <WorkOutputs
    {steps}
    {live}
    owner={transcript.sessionId}
    {onartifact}
    {ondisplay}
  >
    {#if open}
      <div class="rail">
        <StepList
          {steps}
          {transcript}
          workspace={session?.workspace}
          bind:whole
        />
      </div>
    {/if}
  </WorkOutputs>
</div>

<style>
  /* The trace's own size; what it holds, thoughts and prose too, inherits it. */
  .work {
    display: grid;
    gap: var(--space-1);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    line-height: 1.45;
  }
  .line {
    display: flex;
    align-items: baseline;
    gap: var(--space-4);
    width: calc(100% + 12px);
    min-width: 0;
    margin: 0;
    margin-inline: -6px;
    padding: 3px 6px;
    color: var(--muted);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  button.line {
    cursor: pointer;
  }
  button.line:hover {
    color: var(--text);
    background: var(--hover);
  }
  /* The chevron turns about its centre, over the rail. Its ink ends at 16.7
     of 24 pointing right and at 19.5 pointing down, so the words keep 8px
     from the ink in both: they move as it turns. */
  .line :global(.chev) {
    align-self: center;
    margin-inline-end: -4.27px;
    translate: 0 0.075em;
    transition:
      transform var(--dur-base) var(--ease-out),
      margin var(--dur-base) var(--ease-out);
  }
  .line[aria-expanded='true'] :global(.chev) {
    margin-inline-end: -2.64px;
    transform: rotate(90deg);
  }
  .text {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .head {
    display: flex;
    align-items: center;
    gap: var(--space-1);
    min-width: 0;
  }
  .head .line {
    flex: 1;
    width: auto;
  }
  .counts {
    flex: none;
    margin-inline-end: -6px;
    padding: 3px 6px;
    font: inherit;
    font-variant-numeric: tabular-nums;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .counts:hover {
    background: var(--hover);
  }
  .added {
    color: var(--success);
  }
  .removed {
    color: var(--danger);
  }
  /* Steps hang on a rail under the chevron. */
  .rail {
    margin-inline-start: 6px;
    padding-inline-start: 14px;
    border-inline-start: 1px solid var(--line);
  }
  @media (prefers-reduced-motion: reduce) {
    .line :global(.chev) {
      transition: none;
    }
  }
</style>
