<script lang="ts">
  import Pairing from './lib/Pairing.svelte';
</script>

<!-- The workspace loads only once this tab holds the connection. A tab that
     waits for another one must not read or save boards in the meantime. -->
<Pairing>
  {#snippet client()}
    {#await import('./App.svelte') then { default: App }}
      <App />
    {/await}
  {/snippet}
</Pairing>
