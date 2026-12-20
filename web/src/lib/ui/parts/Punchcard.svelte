<!--
  When in the week something happens: a row a day, Monday first, and a dot an
  hour, as wide and as deep as its share of the busiest hour. It is one
  picture to a screen reader, named by `label`, which should say the finding.
-->
<script lang="ts">
  let {
    rows,
    label,
    names = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'],
    pop = false,
  }: {
    /** One row a day, each 24 counts, midnight first. */
    rows: number[][];
    label: string;
    names?: string[];
    /** Dots pop in when it appears. */
    pop?: boolean;
  } = $props();

  const busiest = $derived(Math.max(0, ...rows.flat()));
  const share = (value: number) => (busiest > 0 ? value / busiest : 0);
  const HOURS = [0, 6, 12, 18];
  const hour = (h: number) => `${h % 12 || 12}${h < 12 ? 'a' : 'p'}`;
</script>

<div class="punchcard" class:pop role="img" aria-label={label}>
  {#each rows as row, day (day)}
    <span class="name">{names[day]}</span>
    {#each row as value, h (h)}
      <span
        class="spot"
        title="{names[day]} {hour(h)}: {value.toLocaleString()}"
        style:--size={Math.sqrt(share(value))}
        style:--depth={0.2 + 0.8 * share(value)}
        style:--at={day * 24 + h}
      >
        <i></i>
      </span>
    {/each}
  {/each}
  <span></span>
  {#each { length: 24 } as _, h (h)}
    <span class="hour">{HOURS.includes(h) ? hour(h) : ''}</span>
  {/each}
</div>

<style>
  .punchcard {
    display: grid;
    grid-template-columns: auto repeat(24, minmax(0, 1fr));
    gap: 3px;
    align-items: center;
    min-width: 0;
  }
  .name,
  .hour {
    color: var(--faint);
    font-size: calc(var(--type-2xs) * var(--canvas-scale));
    line-height: 1;
    white-space: nowrap;
  }
  .name {
    padding-inline-end: var(--space-3);
  }
  .hour {
    overflow: visible;
    padding-top: var(--space-2);
  }
  .spot {
    display: grid;
    place-items: center;
    aspect-ratio: 1;
  }
  i {
    width: calc(100% * var(--size));
    aspect-ratio: 1;
    background: color-mix(
      in oklab,
      var(--accent) calc(var(--depth) * 100%),
      transparent
    );
    border-radius: var(--r-full);
  }
  .pop i {
    animation: pop 500ms var(--ease-out) both;
    animation-delay: calc(var(--at) * 3ms);
  }
  @keyframes pop {
    from {
      opacity: 0;
      transform: scale(0.3);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .pop i {
      animation-name: fade;
    }
    @keyframes fade {
      from {
        opacity: 0;
      }
    }
  }
</style>
