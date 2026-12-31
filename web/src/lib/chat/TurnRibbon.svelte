<!--
  A finished turn at a glance: a bar for each step, as wide as it took. It rests
  in greys and takes its colours when `lit`. It is decoration beside the button
  that opens the steps, which says it in words.
-->
<script lang="ts">
  import type { Bar } from '../transcript/thread/bars';

  let { bars, lit = false }: { bars: Bar[]; lit?: boolean } = $props();
</script>

<span class="ribbon" class:lit aria-hidden="true">
  {#each bars as bar, index (index)}
    <i data-kind={bar.kind} style:flex-grow={Math.max(1, bar.ms)}></i>
  {/each}
</span>

<style>
  .ribbon {
    display: flex;
    gap: 1px;
    width: 100%;
    height: 4px;
    overflow: hidden;
    border-radius: 2px;
  }
  /* How strong a bar is says the same in greys as in colour. */
  i {
    --ink: var(--faint);
    --depth: 70%;
    flex: 1 1 0;
    min-width: 2px;
    background: color-mix(in oklab, var(--surface), var(--ink) var(--depth));
    border-radius: 1px;
    transition: background-color var(--dur-base) ease;
  }
  [data-kind='thinking'] {
    --depth: 28%;
  }
  [data-kind='looking'] {
    --depth: 48%;
  }
  .lit i {
    --ink: var(--accent);
  }
  .lit [data-kind='thinking'] {
    --ink: var(--faint);
    --depth: 45%;
  }
  .lit [data-kind='working'] {
    --depth: 100%;
  }
  .lit [data-kind='failed'] {
    --ink: var(--danger);
    --depth: 100%;
  }
  .lit [data-kind='writing'] {
    --ink: var(--text);
    --depth: 100%;
  }
  @media (prefers-reduced-motion: reduce) {
    i {
      transition: none;
    }
  }
</style>
