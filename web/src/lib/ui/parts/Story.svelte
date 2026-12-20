<!--
  A story: full-height cards one at a time, a bar a card along the top that
  fills while the card stays, then the next. A press on the left third goes
  back and anywhere else goes on, except on a control inside the card. ← →
  move, space pauses, and the pause button says it too. A card whose time is
  0 stays until moved on.
-->
<script lang="ts">
  import { untrack, type Snippet } from 'svelte';
  import Button from './Button.svelte';

  let {
    count,
    index = $bindable(0),
    paused = $bindable(false),
    seconds,
    label,
    card,
    actions,
    onshow,
  }: {
    count: number;
    index?: number;
    paused?: boolean;
    /** How long card `i` stays, in seconds; 0 keeps it. */
    seconds: (i: number) => number;
    label: string;
    card: Snippet<[number]>;
    /** Controls at the top end, after the pause button, such as close. */
    actions?: Snippet;
    /** Called once each time a card comes on screen. */
    onshow?: (i: number) => void;
  } = $props();

  let hidden = $state(false);
  const stopped = $derived(paused || hidden);

  $effect(() => {
    const update = () => (hidden = document.hidden);
    update();
    document.addEventListener('visibilitychange', update);
    return () => document.removeEventListener('visibilitychange', update);
  });

  $effect(() => {
    const shown = index;
    untrack(() => onshow?.(shown));
  });

  function go(next: number) {
    index = Math.max(0, Math.min(count - 1, next));
  }

  function press(event: MouseEvent) {
    const target = event.target as Element;
    if (target.closest('button, a, input, select, textarea, [role=button]'))
      return;
    const box = (event.currentTarget as HTMLElement).getBoundingClientRect();
    go(event.clientX - box.left < box.width / 3 ? index - 1 : index + 1);
  }

  function key(event: KeyboardEvent) {
    const onControl = (event.target as Element).closest(
      'button, a, input, select, textarea',
    );
    if (event.key === 'ArrowRight') go(index + 1);
    else if (event.key === 'ArrowLeft') go(index - 1);
    else if (event.key === ' ' && !onControl) paused = !paused;
    else return;
    event.preventDefault();
    event.stopPropagation();
  }
</script>

<!-- Keys from any control inside reach the story. It takes the focus only from a press on a card,
     so the keys keep working there; the tab stops are its buttons, which show the ring. -->
<!-- svelte-ignore a11y_no_noninteractive_element_interactions -->
<section
  class="story"
  class:stopped
  aria-roledescription="story"
  aria-label={label}
  tabindex="-1"
  onkeydown={key}
>
  <header>
    <div class="bars" aria-hidden="true">
      {#each { length: count } as _, i (i)}
        {@const time = seconds(i)}
        <span class="bar" class:done={i < index || (i === index && !time)}>
          {#if i === index && time}
            {#key index}
              <span
                class="fill"
                style:animation-duration="{time}s"
                onanimationend={() => go(index + 1)}
              ></span>
            {/key}
          {/if}
        </span>
      {/each}
    </div>
    <div class="actions">
      <Button
        variant="ghost"
        size="sm"
        icon={paused ? 'play' : 'pause'}
        label={paused ? 'play' : 'pause'}
        onclick={() => (paused = !paused)}
      />
      {@render actions?.()}
    </div>
  </header>
  <!-- svelte-ignore a11y_click_events_have_key_events -->
  <!-- svelte-ignore a11y_no_static_element_interactions -->
  <div class="stage" onclick={press}>
    {#key index}
      <div
        class="card"
        role="group"
        aria-roledescription="card"
        aria-label="{index + 1} of {count}"
        aria-live="polite"
      >
        {@render card(index)}
      </div>
    {/key}
  </div>
</section>

<style>
  /* The bars float over the card, so its glow runs up behind them. */
  .story {
    position: relative;
    display: grid;
    grid-template: minmax(0, 1fr) / minmax(0, 1fr);
    height: 100%;
    min-height: 0;
    overflow: hidden;
    user-select: none;
    -webkit-user-select: none;
  }
  .story:focus {
    outline: none;
  }
  header {
    position: relative;
    z-index: 2;
    grid-area: 1 / 1;
    align-self: start;
    display: flex;
    gap: var(--space-4);
    align-items: center;
    padding: var(--space-5) var(--space-5) 0 var(--space-6);
  }
  .bars {
    display: flex;
    flex: 1;
    gap: var(--space-2);
  }
  .bar {
    flex: 1;
    height: 3px;
    background: color-mix(in oklab, var(--text) 16%, transparent);
    border-radius: var(--r-full);
    overflow: hidden;
  }
  .bar.done {
    background: var(--accent);
  }
  .fill {
    display: block;
    height: 100%;
    background: var(--accent);
    transform-origin: left;
    animation-name: fill;
    animation-timing-function: linear;
    animation-fill-mode: forwards;
  }
  .stopped .fill {
    animation-play-state: paused;
  }
  @keyframes fill {
    from {
      transform: scaleX(0);
    }
  }
  .actions {
    display: flex;
    gap: var(--space-1);
  }
  .stage {
    position: relative;
    grid-area: 1 / 1;
    min-height: 0;
    cursor: pointer;
  }
  .card {
    position: absolute;
    inset: 0;
    display: flex;
    flex-direction: column;
    animation: card-in 450ms var(--ease-out) both;
  }
  @keyframes card-in {
    from {
      opacity: 0;
      transform: translateY(10px) scale(0.985);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    @keyframes card-in {
      from {
        opacity: 0;
      }
    }
  }
</style>
