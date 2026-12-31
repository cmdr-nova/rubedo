<!--
  What a turn did, a line each: its thoughts, its calls, and the mail, jobs and
  sessions that came and went meanwhile. A line opens to the whole of it.
-->
<script lang="ts">
  import type { Session } from '../api';
  import { scrollToShow } from '../sessions/anchors';
  import { stateOf } from '../sessions/agents';
  import {
    callsIn,
    progressLabel,
    type Step,
  } from '../transcript/thread/blocks';
  import { formatElapsed } from '../transcript/moods';
  import { traceLink } from '../transcript/tracelink.svelte';
  import type { Transcript } from '../transcript/transcript.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Markdown from './Markdown.svelte';
  import ToolStep from './ToolStep.svelte';

  let {
    steps,
    transcript,
    workspace = '',
    whole = $bindable(new Set()),
    sessions,
    onsession,
  }: {
    steps: Step[];
    transcript: Transcript;
    workspace?: string;
    /** The lines opened to all they hold, by key. */
    whole?: Set<string>;
    /** The sessions this one started, by id. */
    sessions?: ReadonlyMap<string, Session>;
    onsession?: (session: Session) => void;
  } = $props();

  let element = $state<HTMLElement>();
  let asleep = $state(false);
  const running = $derived(steps.some((step) => step.kind === 'progress'));

  $effect(() => {
    if (!element || !running) return void (asleep = false);
    const watcher = new IntersectionObserver(([entry]) => {
      asleep = !entry.isIntersecting;
    });
    watcher.observe(element);
    return () => watcher.disconnect();
  });

  // A thought keeps its key, and so its place and whether it is open, when it
  // stops streaming and history names it.
  const keyed = $derived.by(() => {
    let thoughts = 0;
    return steps.map((step) => ({
      step,
      key: step.kind === 'thinking' ? `thought:${thoughts++}` : step.key,
    }));
  });

  // A call picked in a trace is brought into view.
  $effect(() => {
    const entry = traceLink.reveal;
    if (!entry || !callsIn(steps).some((call) => call.id === entry)) return;
    traceLink.reveal = null;
    requestAnimationFrame(() => {
      const step = element?.querySelector<HTMLElement>(
        `[data-entry="${CSS.escape(entry)}"]`,
      );
      const scroller = step?.closest<HTMLElement>('.scroller');
      if (step && scroller)
        scrollToShow(scroller, step.getBoundingClientRect());
      else step?.scrollIntoView({ block: 'nearest' });
    });
  });

  function toggle(key: string) {
    const next = new Set(whole);
    if (!next.delete(key)) next.add(key);
    whole = next;
  }

  // A thought's line: its first line, or while it streams its newest, with
  // the markdown marks taken off.
  function gist(text: string, streaming: boolean): string {
    const lines = text.split('\n').filter((line) => line.trim());
    const line = (streaming ? lines.at(-1) : lines[0]) ?? '';
    return line
      .replace(/^\s*(?:#+|[-*+>]|\d+\.)\s+/, '')
      .replace(/\*\*|__|`/g, '')
      .trim();
  }
</script>

<div class="steps" class:asleep bind:this={element}>
  {#each keyed as { step, key } (key)}
    {#if step.kind === 'thinking'}
      {@const streaming = step.key.startsWith('live:')}
      <div class="step" data-kind="thought" data-entry={step.key}>
        <button
          class="line"
          aria-expanded={whole.has(key)}
          onclick={() => toggle(key)}
        >
          <span class="status"><Icon name="thought-bubble" /></span>
          <span class="summary">{gist(step.text, streaming)}</span>
          {#if step.ms}<span class="took">
              {formatElapsed(step.ms)}
            </span>{/if}
        </button>
        {#if whole.has(key)}
          <div class="detail">
            <Markdown text={step.text} {streaming} />
          </div>
        {/if}
      </div>
    {:else if step.kind === 'tool'}
      <ToolStep
        entry={step.entry}
        name={step.name}
        trace={step.trace}
        {workspace}
        done={step.done}
        {transcript}
      />
    {:else if step.kind === 'progress'}
      <div class="step">
        <p class="line">
          <span class="status">
            <span class="spinner" role="status" aria-label="running"></span>
          </span>
          {#if step.name === 'python' && step.title}
            <span class="intent">{step.title}</span>
          {:else}
            <span class="name">{step.name}</span>
            <span class="summary">{progressLabel(step)}</span>
          {/if}
        </p>
      </div>
    {:else if step.kind === 'user'}
      <div class="step" data-kind="mail" data-entry={step.key}>
        <button
          class="line"
          aria-expanded={whole.has(key)}
          onclick={() => toggle(key)}
        >
          <span class="status"><Icon name="message-circle" /></span>
          <span class="text">
            received mail from <b>{step.from?.trim() || 'a subagent'}</b>
          </span>
        </button>
        {#if whole.has(key)}
          <div class="detail"><Markdown text={step.text} /></div>
        {/if}
      </div>
    {:else if step.kind === 'note'}
      <div class="step" data-kind="note" data-entry={step.key}>
        <button
          class="line"
          aria-expanded={whole.has(key)}
          onclick={() => toggle(key)}
        >
          <span class="status"><Icon name="terminal" /></span>
          <span class="text">{step.jobSummary}</span>
        </button>
        {#if whole.has(key)}
          <p class="detail plain">{step.text.trim()}</p>
        {/if}
      </div>
    {:else if step.kind === 'started'}
      {#each step.ids as id (id)}
        {@const session = sessions?.get(id)}
        {#if session}
          <div class="step" data-kind="mail">
            <button class="line" onclick={() => onsession?.(session)}>
              <span class="status"><Icon name="message-circle" /></span>
              <span class="text">
                started <b>{session.name || 'untitled session'}</b>
              </span>
              <span class="took">{stateOf(session)}</span>
            </button>
          </div>
        {/if}
      {/each}
    {/if}
  {/each}
</div>

<style>
  .steps {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: 1px;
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
  .text {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .step {
    min-width: 0;
  }
  .step .summary {
    min-width: 0;
    overflow: hidden;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.25;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .step .intent {
    min-width: 0;
    overflow: hidden;
    color: var(--text);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .step .took {
    margin-inline-start: auto;
    padding-inline-start: var(--space-4);
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    line-height: 1.25;
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .step .name {
    flex: none;
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  /* The bubble ends at 22.3 of 24. Keep 8px from the ink to the words. */
  .step .status {
    display: flex;
    flex: none;
    align-self: center;
    align-items: center;
    translate: 0 0.075em;
    justify-content: flex-end;
    width: 13px;
    height: 16px;
    color: var(--accent);
  }
  [data-kind='thought'] .status {
    color: inherit;
  }
  [data-kind='thought'] .status :global(.icon) {
    margin-inline-end: -1.12px;
  }
  [data-kind='thought'] > .line {
    font-style: italic;
  }
  [data-kind='thought'] .summary {
    font-family: var(--sans);
    font-size: inherit;
    line-height: inherit;
  }
  .detail {
    margin: var(--space-2) 0 var(--space-4);
    margin-inline-start: 24px;
    color: var(--muted);
    font-style: italic;
    line-height: 1.6;
  }
  .detail.plain {
    font-style: normal;
    white-space: pre-wrap;
    overflow-wrap: anywhere;
  }
  [data-kind='mail'] .detail {
    font-style: normal;
  }
  [data-kind='mail'] :is(.status, b) {
    color: var(--subagent);
  }
  .spinner {
    width: 10px;
    height: 10px;
    border: 1.5px solid color-mix(in oklab, currentColor 22%, transparent);
    border-top-color: currentColor;
    border-radius: 50%;
    animation: spin 0.7s linear infinite;
  }
  .asleep .spinner {
    animation-play-state: paused;
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .spinner {
      animation-duration: 2.4s;
    }
  }
</style>
