<!--
  Days as a calendar of squares, a column a week from Monday, each as deep in
  the accent as its share of the busiest day. One square is in the tab order
  and the arrows walk the days; the day picked or pointed at is written under
  the grid, and a picked day is said once to a screen reader.
-->
<script lang="ts">
  let {
    days,
    from,
    to,
    label,
    describe,
  }: {
    days: { date: string; value: number }[];
    /** The first and last day drawn, as `YYYY-MM-DD`. */
    from: string;
    to: string;
    label: string;
    /** One day in words, for its square's name and the readout. */
    describe: (date: string, value: number) => string;
  } = $props();

  const DAY = 86_400_000;
  const parse = (date: string) => Date.parse(`${date}T00:00:00Z`);
  const iso = (time: number) => new Date(time).toISOString().slice(0, 10);

  const values = $derived(new Map(days.map((day) => [day.date, day.value])));
  const busiest = $derived(
    days.reduce((most, day) => Math.max(most, day.value), 0),
  );
  // Monday on or before the first day, so every column is one week.
  const start = $derived(
    parse(from) - ((new Date(parse(from)).getUTCDay() + 6) % 7) * DAY,
  );
  const cells = $derived.by(() => {
    const out: { date: string; value: number; inside: boolean }[] = [];
    const first = parse(from);
    const last = parse(to);
    for (let time = start; time <= last; time += DAY) {
      const date = iso(time);
      out.push({ date, value: values.get(date) ?? 0, inside: time >= first });
    }
    return out;
  });
  // A month's name over the week its first day falls in.
  const months = $derived(
    cells
      .map((cell, index) => ({ cell, index }))
      .filter(({ cell }) => cell.inside && cell.date.endsWith('-01'))
      .map(({ cell, index }) => ({
        column: Math.floor(index / 7) + 1,
        name: new Date(parse(cell.date))
          .toLocaleDateString('en-US', { month: 'short', timeZone: 'UTC' })
          .toLowerCase(),
      })),
  );
  const level = (value: number) =>
    value <= 0 || busiest <= 0
      ? 0
      : Math.min(4, Math.ceil((value / busiest) * 4));

  let picked = $state<string | null>(null);
  // Said once when a day is picked; pointing only changes the readout on screen.
  let announced = $state('');
  let pointed = $state<string | null>(null);
  const shown = $derived(
    cells.find((cell) => cell.date === (pointed ?? picked)) ??
      cells.findLast((cell) => cell.inside && cell.value > 0),
  );
  const current = $derived(picked ?? shown?.date ?? null);

  let grid: HTMLElement;
  // Opens on the newest weeks: a year is wider than a phone.
  $effect(() => {
    void cells.length;
    if (grid) grid.scrollLeft = grid.scrollWidth;
  });

  function pick(cell: { date: string; value: number }) {
    picked = cell.date;
    announced = describe(cell.date, cell.value);
  }

  function move(event: KeyboardEvent, index: number) {
    const step = {
      ArrowLeft: -7,
      ArrowRight: 7,
      ArrowUp: -1,
      ArrowDown: 1,
    }[event.key];
    let next: number | null = step === undefined ? null : index + step;
    if (event.key === 'Home') next = cells.findIndex((cell) => cell.inside);
    if (event.key === 'End') next = cells.length - 1;
    if (next === null) return;
    event.preventDefault();
    event.stopPropagation();
    const cell = cells[next];
    if (!cell?.inside) return;
    pick(cell);
    grid.querySelectorAll<HTMLButtonElement>('button')[next]?.focus();
  }
</script>

<div class="calendar-heatmap">
  <div class="scroll" bind:this={grid}>
    <div class="months" aria-hidden="true">
      {#each months as month (month.column)}
        <span style:grid-column={month.column}>{month.name}</span>
      {/each}
    </div>
    <div class="grid" role="group" aria-label={label}>
      {#each cells as cell, index (cell.date)}
        {#if cell.inside}
          <button
            type="button"
            data-level={level(cell.value)}
            aria-current={cell.date === picked ? 'date' : undefined}
            aria-label={describe(cell.date, cell.value)}
            tabindex={cell.date === current ? 0 : -1}
            onclick={() => pick(cell)}
            onpointerenter={() => (pointed = cell.date)}
            onpointerleave={() => (pointed = null)}
            onkeydown={(event) => move(event, index)}
          ></button>
        {:else}
          <span></span>
        {/if}
      {/each}
    </div>
  </div>
  <div class="foot">
    <p class="readout" aria-hidden="true">
      {shown ? describe(shown.date, shown.value) : ''}
    </p>
    <p class="sr-only" aria-live="polite">{announced}</p>
    <span class="legend" aria-hidden="true">
      less
      {#each [0, 1, 2, 3, 4] as step (step)}<i data-level={step}></i>{/each}
      more
    </span>
  </div>
</div>

<style>
  .calendar-heatmap {
    --cell: 12px;
    --gap: 3px;
    display: grid;
    gap: var(--space-4);
    min-width: 0;
  }
  .scroll {
    display: grid;
    gap: var(--space-2);
    justify-content: start;
    padding: 2px;
    overflow-x: auto;
    scrollbar-width: thin;
  }
  .months,
  .grid {
    display: grid;
    grid-auto-columns: var(--cell);
    gap: var(--gap);
  }
  .months {
    grid-auto-flow: column;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    white-space: nowrap;
  }
  .grid {
    grid-template-rows: repeat(7, var(--cell));
    grid-auto-flow: column;
  }
  button,
  i {
    width: var(--cell);
    height: var(--cell);
    padding: 0;
    background: var(--field);
    border: 0;
    border-radius: 3px;
  }
  button {
    cursor: pointer;
  }
  [data-level='1'] {
    background: color-mix(in oklab, var(--accent) 30%, var(--field));
  }
  [data-level='2'] {
    background: color-mix(in oklab, var(--accent) 55%, var(--field));
  }
  [data-level='3'] {
    background: color-mix(in oklab, var(--accent) 78%, var(--field));
  }
  [data-level='4'] {
    background: var(--accent);
  }
  button:hover,
  button[aria-current] {
    outline: 1.5px solid var(--text);
    outline-offset: 1px;
  }
  button:focus-visible {
    outline: var(--ring);
    outline-offset: 1px;
  }
  .foot {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-3) var(--space-6);
    align-items: center;
    justify-content: space-between;
  }
  .readout {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
  }
  .legend {
    display: inline-flex;
    gap: 3px;
    align-items: center;
    color: var(--faint);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
  }
  .legend i {
    --cell: 10px;
  }
  @media (forced-colors: active) {
    button[data-level='0'] {
      border: 1px solid CanvasText;
    }
  }
</style>
