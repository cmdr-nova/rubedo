<!--
  One card of a story: a small kicker, a headline (a figure in the display
  size, or words), its unit, the sentences and a kaomoji at the foot, over a
  soft glow mixed from two colour roles.
-->
<script lang="ts">
  import type { Snippet } from 'svelte';

  // The speaker colours and danger: the state colours turn muddy as a glow on a dark surface.
  type Role = 'accent' | 'you' | 'subagent' | 'peer' | 'danger';

  let {
    kicker,
    unit,
    kaomoji,
    tone = ['accent', 'you'],
    size = 'display',
    headline,
    children,
  }: {
    kicker: string;
    unit?: string;
    kaomoji: string;
    tone?: [Role, Role];
    /** `display` for a figure, `title` for words that run long, `fit` for either as the card's width allows. */
    size?: 'display' | 'fit' | 'title';
    headline: Snippet;
    children?: Snippet;
  } = $props();
</script>

<article
  class="story-card"
  style:--glow-a="var(--{tone[0]})"
  style:--glow-b="var(--{tone[1]})"
>
  <div class="glow" aria-hidden="true"></div>
  <p class="kicker">{kicker}</p>
  <h2 class="headline" data-size={size}>{@render headline()}</h2>
  {#if unit}<p class="unit">{unit}</p>{/if}
  {#if children}<div class="body">{@render children()}</div>{/if}
  <p class="kaomoji">{kaomoji}</p>
</article>

<style>
  .story-card {
    container: story-card / inline-size;
    position: relative;
    isolation: isolate;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    padding: calc(var(--space-9) + var(--space-4)) var(--space-7) var(--space-7);
    overflow: hidden;
  }
  .glow {
    position: absolute;
    inset: -30%;
    z-index: -1;
    background:
      radial-gradient(circle at 30% 20%, var(--glow-a) 0, transparent 45%),
      radial-gradient(circle at 75% 80%, var(--glow-b) 0, transparent 45%);
    filter: blur(40px);
    opacity: 0.3;
  }
  /* On a dark surface a faint colour reads as grey; screen keeps it a light. */
  :global(:root[data-theme='dark']) .glow {
    mix-blend-mode: screen;
    opacity: 0.34;
  }
  .kicker {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    letter-spacing: 0.12em;
  }
  .headline {
    margin: var(--space-5) 0 var(--space-2);
    font-weight: var(--weight-strong);
    line-height: 1.05;
    letter-spacing: -0.03em;
    overflow-wrap: anywhere;
  }
  .headline[data-size='display'] {
    font-size: calc(var(--type-display) * var(--ui-scale));
  }
  @container story-card (min-width: 360px) {
    .headline[data-size='fit'] {
      font-size: calc(var(--type-display) * var(--ui-scale));
    }
  }
  .headline[data-size='title'],
  .headline[data-size='fit'] {
    font-size: calc(var(--type-3xl) * var(--ui-scale));
    letter-spacing: -0.01em;
  }
  .unit {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .body {
    display: grid;
    gap: var(--space-5);
    margin-top: var(--space-6);
    font-size: calc(var(--type-lg) * var(--ui-scale));
    line-height: 1.5;
    text-wrap: pretty;
  }
  .body > :global(p) {
    margin: 0;
    max-width: 36ch;
  }
  .kaomoji {
    margin: auto 0 0;
    padding-top: var(--space-6);
    color: var(--accent);
    font-family: var(--face);
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    white-space: nowrap;
  }
</style>
