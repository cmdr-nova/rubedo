<!--
  A ranked list: each row a name, its figure at the end, and a bar under it
  as long as its share of the largest. The figures are the reading; the bars
  are drawn for the eye and hidden from screen readers.
-->
<script lang="ts" module>
  export interface BarItem {
    key: string;
    label: string;
    value: number;
    /** The figure as shown; the exact count when absent. */
    text?: string;
    /** A quieter line under the name, such as a share. */
    note?: string;
    title?: string;
  }
</script>

<script lang="ts">
  let {
    items,
    label,
    max,
    mono = false,
    grow = false,
  }: {
    items: BarItem[];
    /** What the list ranks, for screen readers. */
    label: string;
    /** The value a full bar stands for; the largest item by default. */
    max?: number;
    /** Names in the monospace face, for paths. */
    mono?: boolean;
    /** Bars grow in from the start, one after another, when the list appears. */
    grow?: boolean;
  } = $props();

  const whole = $derived(
    max ?? items.reduce((most, item) => Math.max(most, item.value), 0),
  );
  const share = (value: number) =>
    whole > 0 ? Math.min(100, (Math.max(0, value) / whole) * 100) : 0;
</script>

<ol class="bar-list" class:mono class:grow aria-label={label}>
  {#each items as item, index (item.key)}
    <li title={item.title} style:--at={index}>
      <span class="name">{item.label}</span>
      <span class="figure">{item.text ?? item.value.toLocaleString()}</span>
      {#if item.note}<span class="note">{item.note}</span>{/if}
      <span class="track" aria-hidden="true">
        <span class="fill" style:width="{share(item.value)}%"></span>
      </span>
    </li>
  {/each}
</ol>

<style>
  .bar-list {
    display: grid;
    gap: var(--space-5);
    margin: 0;
    padding: 0;
    list-style: none;
  }
  li {
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto;
    gap: var(--space-2) var(--space-5);
    align-items: baseline;
    min-width: 0;
  }
  .name {
    overflow: hidden;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .mono .name {
    font-family: var(--mono);
  }
  .figure {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
  }
  .note {
    grid-column: 1 / -1;
    margin-top: calc(-1 * var(--space-1));
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
  }
  .track {
    grid-column: 1 / -1;
    height: 6px;
    background: var(--field);
    border-radius: var(--r-full);
    overflow: hidden;
  }
  .fill {
    display: block;
    height: 100%;
    background: var(--accent);
    border-radius: inherit;
  }
  .grow .fill {
    transform-origin: left;
    animation: grow 900ms var(--ease-out) both;
    animation-delay: calc(var(--at) * 80ms + 150ms);
  }
  @keyframes grow {
    from {
      transform: scaleX(0);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .grow .fill {
      animation: none;
    }
  }
</style>
