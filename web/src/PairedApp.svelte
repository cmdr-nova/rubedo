<script lang="ts">
  import App from './App.svelte';
  import Pairing from './lib/Pairing.svelte';

  let { invitation }: { invitation: string | null } = $props();
</script>

<Pairing {invitation}>
  {#snippet client()}
    <App />
  {/snippet}
</Pairing>
