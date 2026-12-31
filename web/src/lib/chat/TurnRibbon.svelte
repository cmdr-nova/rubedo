<!--
  A finished turn at a glance: a bar for each step, as wide as it took. It is
  decoration beside the button that opens the steps, which says it in words.
-->
<script lang="ts">
  import type { Bar } from '../transcript/thread/bars';

  let { bars }: { bars: Bar[] } = $props();
</script>

<span class="ribbon" aria-hidden="true">
  {#each bars as bar, index (index)}
    <i data-kind={bar.kind} style:flex-grow={Math.max(1, bar.ms)}></i>
  {/each}
</span>

<style>
  .ribbon {
    display: flex;
    gap: 1px;
    width: 100%;
    height: 8px;
    overflow: hidden;
    border-radius: 2px;
  }
  i {
    flex: 1 1 0;
    min-width: 2px;
    background: var(--accent);
    border-radius: 1.5px;
  }
  [data-kind='thinking'] {
    background: color-mix(in oklab, var(--surface), var(--faint) 45%);
  }
  [data-kind='looking'] {
    background: color-mix(in oklab, var(--surface), var(--accent) 48%);
  }
  [data-kind='failed'] {
    background: var(--danger);
  }
  [data-kind='writing'] {
    background: var(--text);
  }
</style>
