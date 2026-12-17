<script lang="ts">
  import type { Component } from 'svelte';
  import Pairing from './lib/Pairing.svelte';
  import { load, showStartupError } from './lib/pairing/startup';

  // Loaded once, the first time the gate shows the workspace. A failure
  // reloads once for a stale build (lib/startup.ts), then shows the startup
  // error.
  let workspace: Promise<Component> | undefined;
  function loadWorkspace() {
    return (workspace ??= load('app', () => import('./App.svelte')).then(
      (module) => module.default,
    ));
  }
</script>

<!-- The workspace loads only once this tab holds the connection. A tab that
     waits for another one must not read or save boards in the meantime. -->
<Pairing>
  {#snippet client()}
    {#await loadWorkspace()}
      <p class="startup-loading" role="status" data-screen="loading">
        loading…
      </p>
    {:then App}
      <App />
    {:catch}
      <div {@attach showStartupError}></div>
    {/await}
  {/snippet}
</Pairing>
