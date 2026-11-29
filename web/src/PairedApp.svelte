<script lang="ts">
  import Pairing from './lib/Pairing.svelte';

  let { invitation }: { invitation: string | null } = $props();
</script>

<!-- The workspace loads only once this tab holds the connection. A tab that
     waits for another one must not read or save boards in the meantime. -->
<Pairing {invitation}>
  {#snippet client()}
    {#await import('./App.svelte') then { default: App }}
      <App />
    {/await}
  {/snippet}
</Pairing>
