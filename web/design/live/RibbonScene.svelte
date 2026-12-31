<!-- Two finished turns, at rest and lit: one mostly thought, one mostly work with a failure. -->
<script lang="ts">
  import TurnRibbon from '../../src/lib/chat/TurnRibbon.svelte';
  import type { Bar, BarKind } from '../../src/lib/transcript/thread/bars';

  const turn = (...steps: [BarKind, number][]): Bar[] =>
    steps.map(([kind, seconds]) => ({ kind, ms: seconds * 1000 }));
  const turns = {
    'mostly thought': turn(
      ['thinking', 44],
      ['looking', 8],
      ['thinking', 73],
      ['working', 12],
      ['writing', 9],
    ),
    'mostly work': turn(
      ['thinking', 12],
      ['looking', 9],
      ['working', 30],
      ['failed', 13],
      ['working', 13],
      ['looking', 11],
      ['working', 59],
      ['writing', 22],
    ),
  };
</script>

<dl>
  {#each Object.entries(turns) as [name, bars] (name)}
    <dt>{name}</dt>
    <dd><TurnRibbon {bars} /></dd>
    <dd><TurnRibbon {bars} lit /></dd>
  {/each}
</dl>

<style>
  dl {
    display: grid;
    grid-template-columns: auto 120px 120px;
    gap: var(--space-4) var(--space-6);
    align-items: center;
    margin: 0;
    padding: var(--space-6);
    color: var(--muted);
    background: var(--surface);
    border-radius: var(--r-xl);
  }
  dd {
    margin: 0;
  }
</style>
