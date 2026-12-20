<!-- The settings window open on one section, reading the guide daemon's settings. -->
<script lang="ts">
  import { untrack } from 'svelte';
  import Settings from '../../src/lib/Settings.svelte';
  import { settingsNav } from '../../src/lib/settings/settingsNav.svelte';

  let { section = 'appearance' }: { section?: string } = $props();
  // Settings opens on the section asked for when it mounts.
  settingsNav.request = { section: untrack(() => section), board: null };
</script>

<div class="window"><Settings onclose={() => {}} /></div>

<style>
  .window {
    height: 640px;
    overflow: hidden;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>
