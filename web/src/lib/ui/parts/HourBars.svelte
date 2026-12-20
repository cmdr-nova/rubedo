<!--
  A day by the hour: 24 columns on one baseline, midnight first, each as tall
  as its share of the busiest hour, with the busiest drawn full strength. It is
  one picture to a screen reader, named by `label`, which should say the finding.
-->
<script lang="ts">
  let {
    hours,
    label,
  }: {
    /** 24 counts, midnight first. */
    hours: number[];
    label: string;
  } = $props();

  const busiest = $derived(Math.max(0, ...hours));
  const hour = (h: number) => `${h % 12 || 12}${h < 12 ? 'am' : 'pm'}`;
</script>

<div class="hour-bars" role="img" aria-label={label}>
  <div class="bars">
    {#each hours as value, h (h)}
      <span
        class:peak={busiest > 0 && value === busiest}
        title="{hour(h)}: {value.toLocaleString()}"
        style:height="{busiest > 0 ? (value / busiest) * 100 : 0}%"
      ></span>
    {/each}
  </div>
  <div class="ticks" aria-hidden="true">
    <span>12am</span><span>6am</span><span>12pm</span><span>6pm</span><span>
      11pm
    </span>
  </div>
</div>

<style>
  .hour-bars {
    display: grid;
    gap: var(--space-3);
    min-width: 0;
  }
  .bars {
    display: flex;
    gap: 3px;
    align-items: flex-end;
    height: 88px;
  }
  .bars span {
    flex: 1;
    min-height: 2px;
    background: color-mix(in oklab, var(--accent) 55%, var(--field));
    border-radius: 3px 3px 1px 1px;
  }
  .bars span.peak {
    background: var(--accent);
  }
  .ticks {
    display: flex;
    justify-content: space-between;
    color: var(--faint);
    font-size: calc(var(--type-2xs) * var(--canvas-scale));
  }
</style>
