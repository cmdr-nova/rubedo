<script lang="ts">
  import BarList from '../../src/lib/ui/parts/BarList.svelte';
  import { stats } from '../fixtures/stats';
</script>

<div class="column">
  <BarList
    label="models by provider calls"
    items={stats.models.slice(0, 5).map((model) => ({
      key: model.model,
      label: model.model,
      value: model.calls,
      note: `${model.output_tokens.toLocaleString()} tokens written`,
    }))}
  />
  <BarList
    mono
    label="workspaces by sessions"
    items={stats.workspaces.map((place) => ({
      key: place.path,
      label: place.path.replace('/Users/ana', '~'),
      value: place.sessions,
    }))}
  />
</div>

<style>
  .column {
    display: grid;
    gap: var(--space-8);
    width: min(420px, 100%);
  }
</style>
