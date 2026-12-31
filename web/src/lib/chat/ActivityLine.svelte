<!--
  A running turn on one line along the composer's top edge: albedo's face, what
  it is doing now, the agents it has and how long it has been at it. The line
  opens to the turn's steps.
-->
<script lang="ts">
  import type { Session } from '../api';
  import LiveFace from '../LiveFace.svelte';
  import { stateOf } from '../sessions/agents';
  import { callsIn, doingNow, type Step } from '../transcript/thread/blocks';
  import { clock, liveMood } from '../transcript/live.svelte';
  import { formatElapsed } from '../transcript/moods';
  import type { Transcript } from '../transcript/transcript.svelte';
  import { traceLink } from '../transcript/tracelink.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import { readTraces } from '../transcript/thread/inView';
  import StepList from './StepList.svelte';

  let {
    session,
    steps,
    transcript,
    since,
    saying = '',
    agents = [],
    sessions,
    onsession,
    onagents,
  }: {
    session: Session | undefined;
    steps: Step[];
    transcript: Transcript;
    /** When the turn began, in ms. */
    since: number | null;
    /** What to say in place of the newest step. */
    saying?: string;
    /** The agents this turn started or still has working. */
    agents?: Session[];
    /** The sessions this one started, by id. */
    sessions?: ReadonlyMap<string, Session>;
    onsession?: (session: Session) => void;
    onagents?: () => void;
  } = $props();

  /** More agents than this are a number. */
  const DOTS = 5;

  let open = $state(false);
  let root = $state<HTMLElement>();
  let sheet = $state<HTMLElement>();
  let line = $state<HTMLButtonElement>();
  let following = true;

  const now = $derived(saying || doingNow(steps) || liveMood(session));
  const calls = $derived(callsIn(steps));
  const working = $derived(
    agents.filter((agent) => stateOf(agent) === 'working').length,
  );
  const crew = $derived(
    `${agents.length} ${agents.length === 1 ? 'agent' : 'agents'}, ${working} working`,
  );
  const elapsed = $derived.by(() => {
    clock.tick;
    return since ? formatElapsed(Math.max(0, Date.now() - since)) : '';
  });
  $effect(() => clock.use());

  // The open list follows the newest step until the reader scrolls up from it.
  $effect(() => {
    void steps.length;
    if (sheet && following) sheet.scrollTop = sheet.scrollHeight;
  });
  $effect(() => {
    const entry = traceLink.reveal;
    if (!entry || !calls.some((call) => call.id === entry)) return;
    following = false;
    open = true;
  });

  function toggle() {
    following = true;
    open = !open;
  }
  function close(event: KeyboardEvent) {
    if (!open || event.key !== 'Escape') return;
    event.stopPropagation();
    open = false;
    line?.focus();
  }
  $effect(() => {
    if (!open) return;
    const away = (event: PointerEvent) => {
      if (!root?.contains(event.target as Node)) open = false;
    };
    document.addEventListener('pointerdown', away, true);
    return () => document.removeEventListener('pointerdown', away, true);
  });
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div
  class="activity nodrag"
  bind:this={root}
  onkeydown={close}
  {@attach readTraces(calls, (calls) => transcript.traces(calls))}
>
  {#if open}
    <div
      class="sheet nowheel holds-wheel"
      bind:this={sheet}
      role="region"
      aria-label="steps in this turn"
      onscroll={() => {
        if (sheet)
          following =
            sheet.scrollHeight - sheet.scrollTop - sheet.clientHeight < 24;
      }}
    >
      {#if steps.length}
        <StepList
          {steps}
          {transcript}
          workspace={session?.workspace}
          {sessions}
          {onsession}
        />
      {:else}
        <p class="none">nothing yet</p>
      {/if}
    </div>
  {/if}
  <button
    class="line"
    bind:this={line}
    aria-expanded={open}
    title={now}
    onclick={toggle}
  >
    <LiveFace {session} />
    {#key now}<span class="now">{now}</span>{/key}
  </button>
  {#if agents.length}
    <button class="agents" title={crew} aria-label={crew} onclick={onagents}>
      {#if agents.length > DOTS}{working}/{agents.length}{:else}
        {#each agents as agent (agent.id)}
          <i class:working={stateOf(agent) === 'working'}></i>
        {/each}
      {/if}
    </button>
  {/if}
  <span class="time">{elapsed}</span>
  <span class="chev" class:open><Icon name="chevron-right" size={14} /></span>
</div>

<style>
  /* The place line's box, which this stands in for while a turn runs. */
  .activity {
    position: relative;
    display: flex;
    align-items: center;
    gap: var(--space-4);
    margin-inline: 14px;
    padding: var(--space-1) var(--space-5);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-lg) var(--r-lg) 0 0;
  }
  .line {
    display: flex;
    flex: 1;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
    height: var(--h-sm);
    padding: 0;
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    cursor: pointer;
  }
  /* The whole strip opens it. */
  .line::after {
    position: absolute;
    inset: 0;
    border-radius: inherit;
    content: '';
  }
  .line:focus-visible {
    outline: none;
  }
  .line:focus-visible::after {
    border-radius: var(--r-lg) var(--r-lg) 0 0;
    outline: var(--ring);
    outline-offset: -2px;
  }
  @media (hover: hover) {
    .activity:has(> .line:hover) {
      background: color-mix(in oklab, var(--field), var(--text) 4%);
    }
  }
  .now {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
    animation: arrive var(--dur-base) var(--ease-out);
  }
  @keyframes arrive {
    from {
      opacity: 0;
      transform: translateY(3px);
    }
  }
  .agents {
    position: relative;
    z-index: 1;
    display: inline-flex;
    flex: none;
    align-items: center;
    gap: 5px;
    height: var(--h-sm);
    padding: 0 var(--space-3);
    color: var(--subagent);
    font: inherit;
    font-variant-numeric: tabular-nums;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
  }
  .agents:hover {
    background: var(--hover);
  }
  .agents i {
    width: 7px;
    height: 7px;
    border-radius: 50%;
    box-shadow: inset 0 0 0 1.5px var(--faint);
  }
  .agents i.working {
    background: var(--subagent);
    box-shadow: none;
  }
  .time {
    flex: none;
    font-variant-numeric: tabular-nums;
  }
  .chev {
    display: grid;
    flex: none;
    transform: rotate(-90deg);
    transition: transform var(--dur-base) var(--ease-out);
  }
  .chev.open {
    transform: rotate(90deg);
  }
  .sheet {
    position: absolute;
    right: 0;
    bottom: 100%;
    left: 0;
    z-index: 3;
    max-height: min(320px, 45vh);
    padding: var(--space-4) var(--space-5);
    overflow-y: auto;
    overscroll-behavior: contain;
    background: var(--field);
    border-radius: var(--r-lg) var(--r-lg) 0 0;
    box-shadow: var(--float);
    /* No shadow on the line it opens from. */
    clip-path: inset(-64px -64px 0);
    scrollbar-width: thin;
    animation: arrive var(--dur-base) var(--ease-out);
  }
  .none {
    margin: 0;
  }
  @media (prefers-reduced-motion: reduce) {
    .now,
    .sheet {
      animation: none;
    }
    .chev {
      transition: none;
    }
  }
</style>
