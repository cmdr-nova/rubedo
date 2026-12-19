<script lang="ts">
  import Badge from '../ui/parts/Badge.svelte';

  let {
    title,
    scope,
    description,
  }: { title: string; scope: string; description?: string } = $props();
</script>

<div class="section-heading">
  <div class="title-line">
    <h2>{title}</h2>
    <Badge>{scope}</Badge>
  </div>
  {#if description}<p>{description}</p>{/if}
</div>

<style>
  .title-line {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-3) var(--space-5);
  }
  h2 {
    margin: 0;
    color: var(--text);
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
    line-height: 1.45;
    letter-spacing: -0.01em;
  }
  p {
    max-width: 64ch;
    margin: var(--space-2) 0 0;
    color: var(--muted);
  }
</style>
