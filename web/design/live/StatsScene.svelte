<!-- The stats window, reading the guide daemon's year. -->
<script lang="ts">
  import StatsView from '../../src/lib/views/StatsView.svelte';
</script>

<div class="window"><StatsView onwrapped={() => {}} /></div>

<style>
  .window {
    display: flex;
    height: 760px;
    overflow: hidden;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>
