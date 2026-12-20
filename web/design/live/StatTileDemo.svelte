<script lang="ts">
  import StatTile from '../../src/lib/ui/parts/StatTile.svelte';
</script>

<div class="tiles">
  <StatTile value="7,207" label="messages you typed" />
  <StatTile
    value="99.6m"
    label="tokens written"
    title="99,563,498 output tokens"
  />
  <StatTile
    value="458"
    label="turns that failed"
    sub="3% of turns"
    tone="danger"
  />
  <StatTile
    value="59 days"
    label="longest streak"
    sub="october 3 to november 30"
  />
</div>

<style>
  .tiles {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(150px, 1fr));
    gap: var(--space-4);
    width: min(640px, 100%);
  }
</style>
